import Foundation
import ServiceManagement
import AppKit

extension MacAppController {
    // MARK: - Distance Calibration Wizard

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
                    let nearAvg = ProximityPolicy.medianSample(self.calibrationSamples) ?? self.currentRSSI ?? -52
                    self.calibrationNearAverage = nearAvg
                    self.calibrationSamples.removeAll()
                    self.calibrationPhase = .waitingForFar
                    self.setEventText(key: "status.desk_recorded_dbm_click_start", [String(nearAvg)])
                    // 防止用户在「等待远端采样」阶段遗忘离开，导致自动锁屏无限期暂停：90 秒后自动取消校准
                    self.calibrationTimer = Timer.scheduledTimer(withTimeInterval: 90.0, repeats: false) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.calibrationPhase == .waitingForFar else { return }
                            self.cancelCalibration()
                        }
                    }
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
                    let farAvg = ProximityPolicy.medianSample(self.calibrationSamples) ?? self.currentRSSI ?? -76
                    let calibrated = ProximityPolicy.calibratedThresholds(nearRssi: nearAvg, farRssi: farAvg)

                    self.rssiThreshold = calibrated.unlock
                    self.lockRssiThreshold = calibrated.lock
                    self.calibrationSamples.removeAll()
                    self.calibrationNearAverage = nil
                    self.calibrationPhase = .idle
                    NSSound(named: NSSound.Name("Glass"))?.play()
                    self.setEventText(
                        key: "status.calibrated_unlock_lock_dbm",
                        [String(Int(calibrated.unlock)), String(Int(calibrated.lock))]
                    )
                    self.logEvent(
                        key: "log.calibration.done",
                        category: .info,
                        args: [String(nearAvg), String(farAvg), String(Int(calibrated.unlock)), String(Int(calibrated.lock))]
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

    // MARK: - Event Log Forwarding

    func logEvent(
        key: String,
        category: LogEntry.Kind = .info,
        args: [String] = [],
        isKeyEvent: Bool = true
    ) {
        if DebugTrace.shared.isEnabled {
            DebugTrace.shared.log("EVENT", "[\(category.rawValue)] \(appLanguage.render(key: key, args: args))")
        }
        eventLogStore.log(
            key: key,
            category: category,
            args: args,
            isKeyEvent: isKeyEvent,
            language: appLanguage
        )
    }

    func openLogFile() {
        eventLogStore.openLogFile()
    }

    func openDebugLogFile() {
        DebugTrace.shared.openLogFile()
    }

    func clearLogFile() {
        eventLogStore.clearLogFile()
        DebugTrace.shared.clearLogFile()
        setEventText(key: "status.logs_cleared")
    }

    func debugSessionSummary() -> String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "v=\(ver) arch=\(arch) os=\"\(os)\" unlock=\(Int(rssiThreshold)) lock=\(Int(lockRssiThreshold)) delay=\(Int(autoLockDelaySeconds))s lanConflict=\(lanConflictDetectionEnabled) lanRelay=\(lanSignalRelayEnabled) keys=\(singleModeDevices.count)"
    }

    func loadRecentLogs(keyOnly: Bool, limit: Int = 25) -> [LogEntry] {
        eventLogStore.loadRecentLogs(language: appLanguage, keyOnly: keyOnly, limit: limit)
    }

    func loadRecentLogsAsync(keyOnly: Bool, limit: Int = 25) async -> [LogEntry] {
        let store = eventLogStore
        let language = appLanguage
        return await Task.detached(priority: .userInitiated) {
            store.loadRecentLogs(language: language, keyOnly: keyOnly, limit: limit)
        }.value
    }

    // MARK: - Launch at Login & Sudo PAM Helper

    func handleSudoAuthRequest(completion: @escaping (Bool) -> Void) {
        guard isEnabled,
              sudoUnlockEnabled,
              !isPaused,
              !singleModeDevices.isEmpty,
              !screenMonitor.isScreenLocked,
              !MacScreenMonitor.queryCurrentLockState() else {
            completion(false)
            return
        }

        // sudo 为 root 提权操作：严格仅认「屏幕已解锁 + 本机真实 BLE 平滑滤波信号」（绝不接受局域网中继或单包尖峰）
        if let best = bestFreshLocalFilteredSingleKey(maxAge: 8.0) {
            if Double(best.rssi) >= rssiThreshold {
                recordSudoUnlockStat()
                logEvent(key: "log.sudo.authorized", category: .sudo, args: [best.device.name, String(best.rssi)])
                setEventText(key: "status.authorized_sudo_dbm", [String(best.rssi)])
                completion(true)
            } else {
                logEvent(key: "log.sudo.denied_far", category: .warn, args: [best.device.name, String(best.rssi), String(Int(rssiThreshold))])
                setEventText(key: "status.device_too_far_dbm_sudo", [String(best.rssi)])
                completion(false)
            }
        } else {
            logEvent(key: "log.sudo.denied_missing", category: .warn)
            setEventText(key: "status.device_not_nearby_sudo_fell")
            completion(false)
        }
    }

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

    nonisolated static func resolveScriptPath(named scriptName: String) -> String? {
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

        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("scripts/\(scriptName)").path
        if fm.fileExists(atPath: cwdCandidate) {
            return cwdCandidate
        }

        return nil
    }

    var installSudoPamCommand: String {
        if let path = Self.resolveScriptPath(named: "install_sudo_pam.sh") {
            return "sudo zsh \"\(path)\""
        }
        return "sudo zsh ./scripts/install_sudo_pam.sh"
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
        setEventText(key: "status.running_shortcut", [trimmed])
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
