import Foundation
import Darwin

/// 本地 Unix Domain Socket 服务端，接收 pam_owlock.so 发来的终端 sudo 鉴权请求
final class SudoAuthServer {
    let socketPath: String

    private let handlerLock = NSLock()
    private var _onAuthRequest: ((_ completion: @escaping (Bool) -> Void) -> Void)?
    var onAuthRequest: ((_ completion: @escaping (Bool) -> Void) -> Void)? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return _onAuthRequest
        }
        set {
            handlerLock.lock()
            _onAuthRequest = newValue
            handlerLock.unlock()
        }
    }

    private static let queueSpecificKey = DispatchSpecificKey<Void>()
    private var serverFD: Int32 = -1
    private var serverGeneration: UInt64 = 0
    private var boundSocketIdentity: (dev: dev_t, ino: ino_t)?
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "com.hurbai.owlock.sudo-server", qos: .userInteractive)

    init() {
        let uid = getuid()
        self.socketPath = "/tmp/owlock_sudo_\(uid).sock"
        self.queue.setSpecific(key: Self.queueSpecificKey, value: ())
    }

    deinit {
        stop()
    }

    private func syncOnQueue(_ block: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueSpecificKey) != nil {
            block()
        } else {
            queue.sync(execute: block)
        }
    }

    func start() {
        syncOnQueue {
            stopOnQueue()

            unlink(socketPath)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = socketPath.utf8CString
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                close(fd)
                return
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                    for i in 0..<pathBytes.count {
                        dst[i] = pathBytes[i]
                    }
                }
            }

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                close(fd)
                return
            }

            // 仅允许当前用户及 root (sudo PAM) 连接
            chmod(socketPath, 0o600)

            var st = stat()
            if stat(socketPath, &st) == 0 {
                self.boundSocketIdentity = (st.st_dev, st.st_ino)
            } else {
                self.boundSocketIdentity = nil
            }

            guard listen(fd, 8) == 0 else {
                close(fd)
                unlinkIfOwnedSocket()
                return
            }

            // 监听套接字设为非阻塞
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }

            self.serverGeneration &+= 1
            let capturedGen = self.serverGeneration
            self.serverFD = fd

            let capturedFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: capturedFD, queue: queue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingConnections(from: capturedFD, generation: capturedGen)
            }
            // cancelHandler 仅关闭旧文件描述符，绝不异步 unlink socketPath，避免误删后续 start() 新绑定的同名套接字
            source.setCancelHandler {
                close(capturedFD)
            }
            self.acceptSource = source
            source.resume()
        }
    }

    func stop() {
        syncOnQueue {
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        let hadActiveServer = (serverFD >= 0) || (acceptSource != nil)
        serverGeneration &+= 1
        serverFD = -1
        if let source = acceptSource {
            acceptSource = nil
            source.cancel()
        }
        if hadActiveServer {
            unlinkIfOwnedSocket()
        } else {
            boundSocketIdentity = nil
        }
    }

    /// 仅当路径上的文件设备号与 inode 仍与本实例绑定的一致时才 unlink，防止误删新实例或其它进程重建的同名 socket
    private func unlinkIfOwnedSocket() {
        defer { boundSocketIdentity = nil }
        guard let expected = boundSocketIdentity else { return }
        var st = stat()
        if stat(socketPath, &st) == 0, st.st_dev == expected.dev, st.st_ino == expected.ino {
            unlink(socketPath)
        }
    }

    private func acceptPendingConnections(from listeningFD: Int32, generation: UInt64) {
        guard serverGeneration == generation, serverFD == listeningFD, listeningFD >= 0 else { return }
        while serverGeneration == generation && serverFD == listeningFD {
            let clientFD = accept(listeningFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    Self.sendAndClose(fd: clientFD, response: "DENY\n")
                    return
                }
                self.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        // Darwin 下 accept() 会继承监听套接字的 O_NONBLOCK，必须在设置超时与阻塞读写前清除
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }

        // 避免客户端提前 Ctrl+C 断开导致 write 触发 SIGPIPE 杀掉进程
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // 设置读写超时均为 1 秒，防止异常对端永久阻塞工作线程
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 校验对端 UID：只允许 root (sudo) 或当前用户本人
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0,
              (euid == 0 || euid == getuid()) else {
            Self.sendAndClose(fd: fd, response: "DENY\n")
            return
        }

        var buf = [UInt8](repeating: 0, count: 64)
        var n: Int = 0
        repeat {
            n = read(fd, &buf, buf.count - 1)
        } while n < 0 && errno == EINTR

        guard n > 0,
              let line = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              line == "SUDO" else {
            Self.sendAndClose(fd: fd, response: "DENY\n")
            return
        }

        guard let handler = onAuthRequest else {
            Self.sendAndClose(fd: fd, response: "DENY\n")
            return
        }

        var responded = false
        let lock = NSLock()
        handler { allowed in
            lock.lock()
            defer { lock.unlock() }
            guard !responded else { return }
            responded = true
            Self.sendAndClose(fd: fd, response: allowed ? "ALLOW\n" : "DENY\n")
        }
    }

    private static func sendAndClose(fd: Int32, response: String) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0, (flags & O_NONBLOCK) != 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var sendTimeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        let bytes = Array(response.utf8)
        bytes.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < bytes.count {
                let written = write(fd, base.advanced(by: totalWritten), bytes.count - totalWritten)
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        close(fd)
    }
}
