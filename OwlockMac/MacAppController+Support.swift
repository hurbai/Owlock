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
                    self.setEventText(
                        "已记录桌边信号 (\(nearAvg) dBm)，点开始后走远",
                        "已記錄桌邊訊號 (\(nearAvg) dBm)，點開始後走遠",
                        "Desk recorded (\(nearAvg) dBm). Click Start then walk away"
                    )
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
                    self.setEventText(
                        "校准完成：解锁 \(Int(suggestedUnlock)) / 锁屏 \(Int(suggestedLock)) dBm",
                        "校準完成：解鎖 \(Int(suggestedUnlock)) / 鎖屏 \(Int(suggestedLock)) dBm",
                        "Calibrated: Unlock \(Int(suggestedUnlock)) / Lock \(Int(suggestedLock)) dBm"
                    )
                    self.logEvent("距离校准完成 (桌边=\(nearAvg), 远端=\(farAvg)) -> 解锁 \(Int(suggestedUnlock)) / 锁屏 \(Int(suggestedLock)) dBm")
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
        setEventText("已取消距离校准", "已取消距離校準", "Calibration cancelled")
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

    func logEvent(_ msg: String) {
        let line = "[\(Self.logDateFormatter.string(from: Date()))] \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = logFileURL
        logQueue.async {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: url.path) {
                // 日志超过 200 KB 时自动截断保留最近 500 行，防止无限增长
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? Int, size > 200_000,
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    let trimmed = text.split(separator: "\n").suffix(500).joined(separator: "\n") + "\n" + line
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

    struct LogEntry: Identifiable, Equatable {
        enum Kind: Equatable {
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
        let url = logFileURL
        logQueue.sync {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        setEventText("运行日志已清空", "執行日誌已清空", "Logs cleared")
    }

    /// 仅读取日志文件末尾最近记录（不加载全量历史），按最新在前返回
    func loadRecentLogs(keyOnly: Bool, limit: Int = 25) -> [LogEntry] {
        let url = logFileURL
        let raw: String? = logQueue.sync {
            try? String(contentsOf: url, encoding: .utf8)
        }
        guard let raw, !raw.isEmpty else {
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
                if let spaceIdx = ts.lastIndex(of: " ") {
                    let hms = String(ts[ts.index(after: spaceIdx)...])
                    if let dotIdx = hms.firstIndex(of: ".") {
                        timeText = String(hms[..<dotIdx])
                    } else {
                        timeText = hms
                    }
                } else {
                    timeText = ts
                }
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

    // MARK: - Launch at Login & PAM Command

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            setEventText(
                launchAtLogin ? "已开启开机自动启动" : "已关闭开机自动启动",
                launchAtLogin ? "已開啟開機自動啟動" : "已關閉開機自動啟動",
                launchAtLogin ? "Launch at Login enabled" : "Launch at Login disabled"
            )
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            setEventText(
                "开机自启设置失败：请在系统设置中检查登录项",
                "開機自啟設定失敗：請在系統設定中檢查登入項目",
                "Failed to update Launch at Login"
            )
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
        setEventText(
            "已测试运行快捷指令：\(trimmed)",
            "已測試執行捷徑：\(trimmed)",
            "Running shortcut: \(trimmed)"
        )
        logEvent("手动测试快捷指令：\(trimmed)")
    }

    func triggerReturnShortcutIfConfigured() {
        let name = returnShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        MacShortcutsRunner.runShortcut(named: name)
        logEvent("已触发回来快捷指令：\(name)")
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
        setEventText("已清零本地解锁统计", "已歸零本機解鎖統計", "Local unlock stats reset")
        logEvent("已重置本地解锁统计")
    }
}
