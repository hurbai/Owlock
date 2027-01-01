import Foundation
import AppKit

/// Owlock 结构化多语言运行日志与旧版纯文本日志存储引擎。
/// - `mac_events.log`：按当前语言写入人类可读纯文本（供「打开原日志文件」查看）
/// - `mac_events.jsonl`：保存结构化事件 key 与参数，界面切换语言时所有历史日志实时翻译，且分类着色完全独立于语言文本
final class EventLogStore: @unchecked Sendable {
    struct StoredLogRecord: Codable, Equatable {
        let ts: String
        let key: String
        let args: [String]
        let kind: String
        let isKey: Bool
    }

    struct LogEntry: Identifiable, Equatable {
        enum Kind: String, Equatable {
            case unlock
            case lock
            case sudo
            case warn
            case info
        }
        let id: Int
        let time: String
        let message: String
        let kind: Kind
        let isKeyEvent: Bool
    }

    static var defaultDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Owlock")
    }

    let logFileURL: URL
    let structuredLogFileURL: URL

    private let queue: DispatchQueue
    private let maxTextBytes: Int
    private let maxStructuredBytes: Int
    private let keepTailLines: Int
    private let logDateFormatter: DateFormatter

    init(
        directory: URL = EventLogStore.defaultDirectoryURL,
        maxTextBytes: Int = 200_000,
        maxStructuredBytes: Int = 220_000,
        keepTailLines: Int = 500,
        queueLabel: String = "com.owlock.log"
    ) {
        self.logFileURL = directory.appendingPathComponent("mac_events.log")
        self.structuredLogFileURL = directory.appendingPathComponent("mac_events.jsonl")
        self.maxTextBytes = maxTextBytes
        self.maxStructuredBytes = maxStructuredBytes
        self.keepTailLines = keepTailLines
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        df.locale = Locale(identifier: "en_US_POSIX")
        self.logDateFormatter = df
    }

    /// 异步写入结构化 JSONL 日志与纯文本日志（超过体积阈值时自动滚动截断保留尾部行）
    func log(
        key: String,
        category: LogEntry.Kind = .info,
        args: [String] = [],
        isKeyEvent: Bool = true,
        language: AppLanguage,
        timestamp: Date = Date()
    ) {
        let rendered = language.render(key: key, args: args)
        let textURL = logFileURL
        let jsonURL = structuredLogFileURL
        let maxText = maxTextBytes
        let maxJson = maxStructuredBytes
        let keepTail = keepTailLines

        queue.async { [self] in
            let nowStr = logDateFormatter.string(from: timestamp)
            let plainLine = "[\(nowStr)] \(rendered)\n"
            let record = StoredLogRecord(ts: nowStr, key: key, args: args, kind: category.rawValue, isKey: isKeyEvent)
            let jsonLineData: Data? = (try? JSONEncoder().encode(record)).map { $0 + Data([0x0A]) }
            let plainData = plainLine.data(using: .utf8)

            let fm = FileManager.default
            let dir = textURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if let plainData {
                Self.appendLogData(plainData, line: plainLine, to: textURL, maxBytes: maxText, keepTailLines: keepTail)
            }
            if let jsonLineData, let jsonStr = String(data: jsonLineData, encoding: .utf8) {
                Self.appendLogData(jsonLineData, line: jsonStr, to: jsonURL, maxBytes: maxJson, keepTailLines: keepTail)
            }
        }
    }

    /// 等待所有挂起的异步日志写入落盘（供测试与诊断使用）
    func flush() {
        queue.sync {}
    }

    /// 确保纯文本日志文件存在后使用系统默认编辑器打开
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

    /// 清空纯文本日志与结构化 JSONL 日志
    func clearLogFile() {
        let textURL = logFileURL
        let jsonURL = structuredLogFileURL
        queue.sync {
            let fm = FileManager.default
            let dir = textURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? "".write(to: textURL, atomically: true, encoding: .utf8)
            try? "".write(to: jsonURL, atomically: true, encoding: .utf8)
        }
    }

    /// 优先从结构化多语言日志实时按当前语言渲染（切语言瞬间同步翻译全部历史记录）；
    /// 仅当 `mac_events.jsonl` 不存在或为空时，才按需回退读取旧版纯文本 `mac_events.log`，避免主线程双重磁盘 I/O。
    func loadRecentLogs(
        language: AppLanguage,
        keyOnly: Bool,
        limit: Int = 25
    ) -> [LogEntry] {
        enum RawPayload {
            case structured(String)
            case legacyPlainText(String)
            case empty
        }

        let jsonURL = structuredLogFileURL
        let textURL = logFileURL
        let payload: RawPayload = queue.sync {
            if let jsonRaw = try? String(contentsOf: jsonURL, encoding: .utf8),
               !jsonRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .structured(jsonRaw)
            }
            if let textRaw = try? String(contentsOf: textURL, encoding: .utf8),
               !textRaw.isEmpty {
                return .legacyPlainText(textRaw)
            }
            return .empty
        }

        switch payload {
        case .structured(let jsonRaw):
            return Self.parseStructuredLogs(jsonRaw, language: language, keyOnly: keyOnly, limit: limit)
        case .legacyPlainText(let textRaw):
            return Self.parseLegacyPlainTextLogs(textRaw, keyOnly: keyOnly, limit: limit)
        case .empty:
            return []
        }
    }

    // MARK: - Parsing & Rotation Helpers

    static func parseStructuredLogs(
        _ jsonRaw: String,
        language: AppLanguage,
        keyOnly: Bool,
        limit: Int
    ) -> [LogEntry] {
        let tailLines = jsonRaw.split(separator: "\n", omittingEmptySubsequences: true).suffix(450)
        let decoder = JSONDecoder()
        var entries: [LogEntry] = []
        entries.reserveCapacity(limit)

        for (offset, rawLine) in tailLines.reversed().enumerated() {
            guard let data = rawLine.data(using: .utf8),
                  let rec = try? decoder.decode(StoredLogRecord.self, from: data) else { continue }
            if keyOnly && !rec.isKey { continue }

            let timeText = extractHMS(from: rec.ts)
            let msg = rec.key.isEmpty
                ? (rec.args.first ?? "")
                : language.render(key: rec.key, args: rec.args)
            let kind = LogEntry.Kind(rawValue: rec.kind) ?? .info
            entries.append(LogEntry(id: offset, time: timeText, message: msg, kind: kind, isKeyEvent: rec.isKey))
            if entries.count >= limit { break }
        }
        return entries
    }

    static func parseLegacyPlainTextLogs(
        _ raw: String,
        keyOnly: Bool,
        limit: Int
    ) -> [LogEntry] {
        let tailLines = raw.split(separator: "\n", omittingEmptySubsequences: true).suffix(450)
        var entries: [LogEntry] = []
        entries.reserveCapacity(limit)

        for (offset, rawLine) in tailLines.reversed().enumerated() {
            let line = String(rawLine)
            var timeText = ""
            var msg = line
            if line.hasPrefix("["), let closeIdx = line.firstIndex(of: "]") {
                let ts = String(line[line.index(after: line.startIndex)..<closeIdx])
                timeText = extractHMS(from: ts)
                let afterBracket = line.index(after: closeIdx)
                msg = String(line[afterBracket...]).trimmingCharacters(in: .whitespaces)
            }

            let isNoisy = msg.contains("蓝牙连接已断开")
                || msg.contains("蓝牙连接成功")
                || msg.contains("蓝牙连接失败")
                || msg.contains("单端主动连接已断开")
                || msg.contains("单端主动连接成功")
                || msg.contains("单端主动连接失败")
                || msg.hasPrefix("解锁诊断:")
                || msg.hasPrefix("首轮未开诊断:")
                || msg.hasPrefix("首轮回车未生效")
            let isKey = !isNoisy
            if keyOnly && !isKey { continue }

            let kind: LogEntry.Kind
            if msg.contains("已成功解锁") || msg.contains("已自动解锁") {
                kind = .unlock
            } else if msg.contains("自动锁屏") || msg.contains("已离开") || msg.contains("启动屏保") {
                kind = .lock
            } else if msg.contains("sudo") {
                kind = .sudo
            } else if msg.contains("失败") || msg.contains("未解开") || msg.contains("拒绝") || msg.contains("暂缓") || msg.contains("冷却期") || msg.contains("严格手动锁屏") {
                kind = .warn
            } else {
                kind = .info
            }

            entries.append(LogEntry(id: offset, time: timeText, message: msg, kind: kind, isKeyEvent: isKey))
            if entries.count >= limit { break }
        }
        return entries
    }

    static func extractHMS(from ts: String) -> String {
        if let spaceIdx = ts.lastIndex(of: " ") {
            let hms = String(ts[ts.index(after: spaceIdx)...])
            if let dotIdx = hms.firstIndex(of: ".") {
                return String(hms[..<dotIdx])
            }
            return hms
        }
        return ts
    }

    private static func appendLogData(
        _ data: Data,
        line: String,
        to url: URL,
        maxBytes: Int,
        keepTailLines: Int
    ) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > maxBytes,
               let text = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = text.split(separator: "\n").suffix(keepTailLines).joined(separator: "\n") + "\n" + line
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

typealias LogEntry = EventLogStore.LogEntry
