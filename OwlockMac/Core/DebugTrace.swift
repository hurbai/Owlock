import Foundation
import AppKit

/// 临时可选的底层调试诊断日志（默认关闭，排查蓝牙/双机协同/解锁延迟完成后可整体移除）。
/// - 独立写入 `~/Library/Application Support/Owlock/mac_debug.log`，绝不挤占主日志 `mac_events.log` / `mac_events.jsonl`；
/// - 关闭时通过 `@autoclosure` 零字符串拼接、零磁盘写入；
/// - 严禁记录登录密码、钥匙串密钥内容或用户私有绝对路径。
final class DebugTrace: @unchecked Sendable {
    static let shared = DebugTrace()

    static var defaultDirectoryURL: URL {
        EventLogStore.defaultDirectoryURL
    }

    let logFileURL: URL

    private let stateLock = NSLock()
    private var _isEnabled: Bool
    private var throttleTimestamps: [String: Date] = [:]

    private let queue: DispatchQueue
    private let maxBytes: Int
    private let keepTailLines: Int
    private let dateFormatter: DateFormatter

    var isEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isEnabled
    }

    init(
        directory: URL = DebugTrace.defaultDirectoryURL,
        enabledByDefault: Bool = OwlockDefaults.bool(
            OwlockDefaults.Key.debugTraceEnabled,
            default: OwlockDefaults.debugTraceEnabled
        ),
        maxBytes: Int = 1_000_000,
        keepTailLines: Int = 4_000,
        queueLabel: String = "com.owlock.debug_trace"
    ) {
        self.logFileURL = directory.appendingPathComponent("mac_debug.log")
        self._isEnabled = enabledByDefault
        self.maxBytes = maxBytes
        self.keepTailLines = keepTailLines
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        self.dateFormatter = df
    }

    static func shortId(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }

    func setEnabled(_ enabled: Bool, sessionSummary: @autoclosure () -> String = "") {
        stateLock.lock()
        let changed = (_isEnabled != enabled)
        _isEnabled = enabled
        if !enabled {
            throttleTimestamps.removeAll()
        }
        stateLock.unlock()

        if enabled && changed {
            let summary = sessionSummary()
            writeLine(category: "TRACE", message: "=== DEBUG TRACE ENABLED \(summary) ===", timestamp: Date())
        }
    }

    func logSessionStart(_ summary: @autoclosure () -> String) {
        guard isEnabled else { return }
        writeLine(category: "TRACE", message: "=== SESSION START \(summary()) ===", timestamp: Date())
    }

    func log(
        _ category: String,
        _ message: @autoclosure () -> String,
        timestamp: Date = Date()
    ) {
        guard isEnabled else { return }
        writeLine(category: category, message: message(), timestamp: timestamp)
    }

    func logThrottled(
        key: String,
        minInterval: TimeInterval,
        category: String,
        _ message: @autoclosure () -> String,
        timestamp: Date = Date()
    ) {
        stateLock.lock()
        guard _isEnabled else {
            stateLock.unlock()
            return
        }
        if let last = throttleTimestamps[key], timestamp.timeIntervalSince(last) < minInterval {
            stateLock.unlock()
            return
        }
        throttleTimestamps[key] = timestamp
        if throttleTimestamps.count > 256 {
            let cutoff = timestamp.addingTimeInterval(-300.0)
            throttleTimestamps = throttleTimestamps.filter { $0.value >= cutoff }
        }
        stateLock.unlock()

        writeLine(category: category, message: message(), timestamp: timestamp)
    }

    func flush() {
        queue.sync {}
    }

    func openLogFile() {
        let url = logFileURL
        queue.sync {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if !fm.fileExists(atPath: url.path) {
                try? "".write(to: url, atomically: true, encoding: .utf8)
            }
        }
        NSWorkspace.shared.open(url)
    }

    func clearLogFile() {
        let url = logFileURL
        stateLock.lock()
        throttleTimestamps.removeAll()
        stateLock.unlock()
        queue.sync {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func writeLine(category: String, message: String, timestamp: Date) {
        let url = logFileURL
        let maxBytes = self.maxBytes
        let keepTail = self.keepTailLines

        queue.async { [self] in
            let ts = dateFormatter.string(from: timestamp)
            let line = "[\(ts)] [\(category)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: url.path) {
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? Int, size > maxBytes,
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    let trimmed = text.split(separator: "\n").suffix(keepTail).joined(separator: "\n") + "\n" + line
                    try? trimmed.write(to: url, atomically: true, encoding: .utf8)
                    return
                }
                if let fh = try? FileHandle(forWritingTo: url) {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                    try? fh.close()
                }
            } else {
                try? data.write(to: url)
            }
        }
    }
}
