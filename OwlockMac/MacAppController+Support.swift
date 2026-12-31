import Foundation
import ServiceManagement
import AppKit

extension MacAppController {
    // MARK: - Calibration

    func startNearCalibration() {
        calibrationTimer?.invalidate()
        calibrationSamples.removeAll()
        calibrationNearAverage = nil
        weakSignalSince = nil

        if let rssi = currentRSSI {
            calibrationSamples.append(rssi)
        }

        calibrationNearSecondsRemaining = 4
        calibrationPhase = .samplingNear(secondsLeft: calibrationNearSecondsRemaining)
        calibrationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let rssi = self.currentRSSI {
                    self.calibrationSamples.append(rssi)
                }
                self.calibrationNearSecondsRemaining -= 1
                if self.calibrationNearSecondsRemaining > 0 {
                    self.calibrationPhase = .samplingNear(secondsLeft: self.calibrationNearSecondsRemaining)
                } else {
                    self.calibrationTimer?.invalidate()
                    self.calibrationTimer = nil
                    let nearAvg = self.medianCalibrationSample() ?? self.currentRSSI ?? -52
                    self.calibrationNearAverage = nearAvg
                    self.calibrationSamples.removeAll()
                    self.calibrationPhase = .waitingForFar
                    self.setEventText(key: "status.desk_recorded_dbm_click_start", [String(describing: nearAvg)])
                }
            }
        }
    }

    func startFarCalibration() {
        calibrationTimer?.invalidate()
        calibrationSamples.removeAll()
        weakSignalSince = nil

        // 先给 5 秒倒计时让用户起身走到想锁屏的位置，再自动采样 4 秒
        calibrationWalkSecondsRemaining = 5
        calibrationFarSecondsRemaining = 4
        calibrationPhase = .walkingToFar(secondsLeft: calibrationWalkSecondsRemaining)
        calibrationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.calibrationWalkSecondsRemaining > 1 {
                    self.calibrationWalkSecondsRemaining -= 1
                    self.calibrationPhase = .walkingToFar(secondsLeft: self.calibrationWalkSecondsRemaining)
                    return
                } else if self.calibrationWalkSecondsRemaining == 1 {
                    self.calibrationWalkSecondsRemaining = 0
                    self.calibrationSamples.removeAll()
                    self.calibrationPhase = .samplingFar(secondsLeft: self.calibrationFarSecondsRemaining)
                    if let rssi = self.currentRSSI {
                        self.calibrationSamples.append(rssi)
                    }
                    return
                }

                if let rssi = self.currentRSSI {
                    self.calibrationSamples.append(rssi)
                }
                self.calibrationFarSecondsRemaining -= 1
                if self.calibrationFarSecondsRemaining > 0 {
                    self.calibrationPhase = .samplingFar(secondsLeft: self.calibrationFarSecondsRemaining)
                } else {
                    self.calibrationTimer?.invalidate()
                    self.calibrationTimer = nil
                    let nearAvg = self.calibrationNearAverage ?? -52
                    let farAvg = self.medianCalibrationSample() ?? self.currentRSSI ?? -76
                    let mid = Double(nearAvg + farAvg) / 2.0
                    let suggestedUnlock = min(-48.0, max(-87.0, (mid + 2.0).rounded()))
                    let rawLock = min(Double(farAvg) + 2.0, suggestedUnlock - 6.0)
                    let suggestedLock = min(-48.0, max(-87.0, rawLock.rounded()))

                    self.rssiThreshold = suggestedUnlock
                    self.lockRssiThreshold = suggestedLock
                    self.calibrationSamples.removeAll()
                    self.calibrationNearAverage = nil
                    self.calibrationPhase = .idle
                    NSSound(named: NSSound.Name("Glass"))?.play()
                    self.setEventText(key: "status.calibrated_unlock_lock_dbm", [String(describing: Int(suggestedUnlock)), String(describing: Int(suggestedLock))])
                    self.logEvent(
                        key: "log.calibration.done",
                        category: .info,
                        args: [String(nearAvg), String(farAvg), String(Int(suggestedUnlock)), String(Int(suggestedLock))]
                    )
                }
            }
        }
    }

    func cancelCalibration() {
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        calibrationNearSecondsRemaining = 0
        calibrationWalkSecondsRemaining = 0
        calibrationFarSecondsRemaining = 0
        calibrationSamples.removeAll()
        calibrationNearAverage = nil
        calibrationPhase = .idle
        setEventText(key: "status.calibration_cancelled")
    }

    private func medianCalibrationSample() -> Int? {
        guard !calibrationSamples.isEmpty else { return nil }
        let sorted = calibrationSamples.sorted()
        return sorted[sorted.count / 2]
    }

    // MARK: - Logging & Log Viewer

    private static let logDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        df.locale = Locale(identifier: "zh_CN")
        return df
    }()

    private var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Owlock/mac_events.log")
    }

    private var structuredLogFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Owlock/mac_events.jsonl")
    }

    private struct StoredLogRecord: Codable {
        let ts: String
        let key: String
        let args: [String]
        let kind: String
        let isKey: Bool
    }

    /// 写入结构化多语言运行日志：
    /// - `mac_events.log`：按当前语言写入纯净人类可读文本（点击「打开原日志文件」时清爽易读）
    /// - `mac_events.jsonl`：保存结构化事件 key 与参数，界面切换语言时所有历史日志实时翻译，且分类着色完全独立于语言文本
    func logEvent(
        key: String,
        category: LogEntry.Kind = .info,
        args: [String] = [],
        isKeyEvent: Bool = true
    ) {
        let nowStr = Self.logDateFormatter.string(from: Date())
        let rendered = appLanguage.render(key: key, args: args)
        let plainLine = "[\(nowStr)] \(rendered)\n"
        let record = StoredLogRecord(ts: nowStr, key: key, args: args, kind: category.rawValue, isKey: isKeyEvent)
        let jsonLineData: Data? = (try? JSONEncoder().encode(record)).map { $0 + Data([0x0A]) }
        let plainData = plainLine.data(using: .utf8)
        let textURL = logFileURL
        let jsonURL = structuredLogFileURL

        logQueue.async {
            let fm = FileManager.default
            let dir = textURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if let plainData {
                Self.appendLogData(plainData, line: plainLine, to: textURL, maxBytes: 200_000, keepTailLines: 500)
            }
            if let jsonLineData, let jsonStr = String(data: jsonLineData, encoding: .utf8) {
                Self.appendLogData(jsonLineData, line: jsonStr, to: jsonURL, maxBytes: 220_000, keepTailLines: 500)
            }
        }
    }

    /// 兼容兜底：写入非模板化原始诊断文本
    func logEvent(_ msg: String, category: LogEntry.Kind = .info, isKeyEvent: Bool = true) {
        let nowStr = Self.logDateFormatter.string(from: Date())
        let plainLine = "[\(nowStr)] \(msg)\n"
        let record = StoredLogRecord(ts: nowStr, key: "", args: [msg], kind: category.rawValue, isKey: isKeyEvent)
        let jsonLineData: Data? = (try? JSONEncoder().encode(record)).map { $0 + Data([0x0A]) }
        let plainData = plainLine.data(using: .utf8)
        let textURL = logFileURL
        let jsonURL = structuredLogFileURL

        logQueue.async {
            let fm = FileManager.default
            let dir = textURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if let plainData {
                Self.appendLogData(plainData, line: plainLine, to: textURL, maxBytes: 200_000, keepTailLines: 500)
            }
            if let jsonLineData, let jsonStr = String(data: jsonLineData, encoding: .utf8) {
                Self.appendLogData(jsonLineData, line: jsonStr, to: jsonURL, maxBytes: 220_000, keepTailLines: 500)
            }
        }
    }

    private nonisolated static func appendLogData(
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

    func openLogFile() {
        let url = logFileURL
        logQueue.sync {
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
        let textURL = logFileURL
        let jsonURL = structuredLogFileURL
        logQueue.sync {
            let fm = FileManager.default
            let dir = textURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? "".write(to: textURL, atomically: true, encoding: .utf8)
            try? "".write(to: jsonURL, atomically: true, encoding: .utf8)
        }
        setEventText(key: "status.logs_cleared")
    }

    /// 优先从结构化多语言日志实时按当前语言渲染（切语言瞬间同步翻译全部历史记录），若尚无结构化日志则自动兼容读取旧版纯文本日志
    func loadRecentLogs(keyOnly: Bool, limit: Int = 25) -> [LogEntry] {
        let jsonURL = structuredLogFileURL
        let textURL = logFileURL
        let (jsonRaw, textRaw): (String?, String?) = logQueue.sync {
            (try? String(contentsOf: jsonURL, encoding: .utf8),
             try? String(contentsOf: textURL, encoding: .utf8))
        }

        if let jsonRaw, !jsonRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tailLines = jsonRaw.split(separator: "\n", omittingEmptySubsequences: true).suffix(450)
            let decoder = JSONDecoder()
            var entries: [LogEntry] = []
            entries.reserveCapacity(limit)

            for (offset, rawLine) in tailLines.reversed().enumerated() {
                guard let data = rawLine.data(using: .utf8),
                      let rec = try? decoder.decode(StoredLogRecord.self, from: data) else { continue }
                if keyOnly && !rec.isKey { continue }

                let timeText = Self.extractHMS(from: rec.ts)
                let msg = rec.key.isEmpty
                    ? (rec.args.first ?? "")
                    : appLanguage.render(key: rec.key, args: rec.args)
                let kind = LogEntry.Kind(rawValue: rec.kind) ?? .info
                entries.append(LogEntry(id: offset, time: timeText, message: msg, kind: kind, isKeyEvent: rec.isKey))
                if entries.count >= limit { break }
            }
            return entries
        }

        guard let raw = textRaw, !raw.isEmpty else {
            return []
        }
        let tailLines = raw.split(separator: "\n", omittingEmptySubsequences: true).suffix(450)
        var entries: [LogEntry] = []
        entries.reserveCapacity(limit)

        for (offset, rawLine) in tailLines.reversed().enumerated() {
            let line = String(rawLine)
            var timeText = ""
            var msg = line
            if line.hasPrefix("["), let closeIdx = line.firstIndex(of: "]") {
                let ts = String(line[line.index(after: line.startIndex)..<closeIdx])
                timeText = Self.extractHMS(from: ts)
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

    private static func extractHMS(from ts: String) -> String {
        if let spaceIdx = ts.lastIndex(of: " ") {
            let hms = String(ts[ts.index(after: spaceIdx)...])
            if let dotIdx = hms.firstIndex(of: ".") {
                return String(hms[..<dotIdx])
            }
            return hms
        }
        return ts
    }

    // MARK: - Launch at Login & PAM Command

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            if launchAtLogin {
                setEventText(key: "status.launch_at_login_enabled")
            } else {
                setEventText(key: "status.launch_at_login_disabled")
            }
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            setEventText(key: "status.failed_to_update_launch_at")
        }
    }

    nonisolated private static func resolveScriptPath(named scriptName: String) -> String? {
        let fm = FileManager.default

        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("scripts/\(scriptName)").path,
           fm.fileExists(atPath: bundled) {
            return bundled
        }

        var bundleDir = Bundle.main.bundleURL.deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = bundleDir.appendingPathComponent("scripts/\(scriptName)").path
            if fm.fileExists(atPath: candidate) {
                return candidate
            }
            let parent = bundleDir.deletingLastPathComponent()
            if parent.path == bundleDir.path { break }
            bundleDir = parent
        }

        var sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = sourceDir.appendingPathComponent("scripts/\(scriptName)").path
            if fm.fileExists(atPath: candidate) {
                return candidate
            }
            let parent = sourceDir.deletingLastPathComponent()
            if parent.path == sourceDir.path { break }
            sourceDir = parent
        }

        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("scripts/\(scriptName)").path
        if fm.fileExists(atPath: cwdCandidate) {
            return cwdCandidate
        }

        return nil
    }

    var installSudoPamCommand: String {
        if let path = Self.resolveScriptPath(named: "install_sudo_pam.sh") {
            return "sudo \"\(path)\""
        }
        return "sudo ./scripts/install_sudo_pam.sh"
    }

    static func checkSudoPamInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: "/usr/local/lib/pam/pam_owlock.so"),
              let pamContent = try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8) else {
            return false
        }
        return pamContent.contains("pam_owlock.so")
    }

    // MARK: - Shortcuts Automation & Local Unlock Stats

    func refreshAvailableShortcuts() {
        MacShortcutsRunner.fetchAvailableShortcuts { [weak self] list in
            Task { @MainActor [weak self] in
                self?.availableShortcuts = list
            }
        }
    }

    func testShortcut(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        MacShortcutsRunner.runShortcut(named: trimmed)
        setEventText(key: "status.running_shortcut", [String(describing: trimmed)])
        logEvent(key: "log.shortcut.test", category: .info, args: [trimmed])
    }

    func triggerReturnShortcutIfConfigured() {
        let name = returnShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        MacShortcutsRunner.runShortcut(named: name)
        logEvent(key: "log.shortcut.return", category: .info, args: [name])
    }

    func recordDesktopUnlockStat(firstRound: Bool) {
        unlockStats.totalUnlocks += 1
        if firstRound {
            unlockStats.firstRoundUnlocks += 1
        }
        unlockStats.save()
    }

    func recordSudoUnlockStat() {
        unlockStats.sudoUnlocks += 1
        unlockStats.save()
    }

    func recordAutoLockStat() {
        unlockStats.autoLocks += 1
        unlockStats.save()
    }

    func resetUnlockStats() {
        unlockStats = UnlockStats()
        unlockStats.save()
        setEventText(key: "status.local_unlock_stats_reset")
        logEvent(key: "log.stats.reset", category: .info)
    }
}
