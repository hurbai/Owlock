import Foundation
import Darwin

struct SubprocessResult: Sendable, Equatable {
    let status: Int32
    let stdout: String
    let stderr: String
}

/// 安全的外部子进程执行器：
/// - 使用 `DispatchGroup` 并发排空 `stdout` 与 `stderr` 双管道，杜绝输出超过管道缓冲上限时父子进程互相死锁；
/// - 始终将 `standardInput` 重定向至 `/dev/null`，防止子进程等待终端输入而挂起；
/// - 支持超时保护，避免子进程异常挂起或孙进程继承管道 FD 永久阻塞更新/签名流程。
enum SubprocessRunner {
    static let defaultTimeoutSeconds: TimeInterval = 60.0
    static let timedOutExitStatus: Int32 = 124

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func set(_ newData: Data) {
            lock.lock()
            storage = newData
            lock.unlock()
        }

        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    @discardableResult
    static func run(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: TimeInterval = defaultTimeoutSeconds
    ) throws -> SubprocessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        try proc.run()

        // 父进程立即关闭管道写端，确保子进程退出后读端能收到 EOF
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let outBox = DataBox()
        let errBox = DataBox()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let readData = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            outBox.set(readData)
            try? outPipe.fileHandleForReading.close()
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let readData = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            errBox.set(readData)
            try? errPipe.fileHandleForReading.close()
            ioGroup.leave()
        }

        let deadline: DispatchTime = timeout > 0 ? (.now() + timeout) : .distantFuture
        if exitSemaphore.wait(timeout: deadline) == .timedOut {
            terminateProcessTree(proc)
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            return SubprocessResult(
                status: timedOutExitStatus,
                stdout: "",
                stderr: "Process timed out after \(String(format: "%.1f", timeout))s"
            )
        }

        // 子进程已退出：给管道排空最多 2 秒余量，防止孙进程继承管道写端导致永久阻塞
        let drainDeadline = DispatchTime.now() + 2.0
        var drainedCleanly = (ioGroup.wait(timeout: drainDeadline) == .success)
        if !drainedCleanly {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            drainedCleanly = (ioGroup.wait(timeout: .now() + 0.5) == .success)
        }

        guard drainedCleanly else {
            return SubprocessResult(status: proc.terminationStatus, stdout: "", stderr: "")
        }

        let stdout = String(data: outBox.get(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: errBox.get(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SubprocessResult(status: proc.terminationStatus, stdout: stdout, stderr: stderr)
    }

    /// 静默执行外部进程（将 stdin / stdout / stderr 全部重定向到 `/dev/null`），返回进程退出码。
    @discardableResult
    static func runQuiet(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: TimeInterval = defaultTimeoutSeconds
    ) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        try proc.run()
        let deadline: DispatchTime = timeout > 0 ? (.now() + timeout) : .distantFuture
        if exitSemaphore.wait(timeout: deadline) == .timedOut {
            terminateProcessTree(proc)
            return timedOutExitStatus
        }
        return proc.terminationStatus
    }

    private static func terminateProcessTree(_ proc: Process) {
        guard proc.isRunning else { return }
        proc.terminate()
        let graceEnd = Date().addingTimeInterval(0.4)
        while proc.isRunning && Date() < graceEnd {
            usleep(20_000)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }
}
