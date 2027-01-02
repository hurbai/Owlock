import Foundation
import IOKit.pwr_mgt

extension MacAppController {
    // MARK: - Proximity & Screen Monitor Wiring

    func bindProximityCallbacks() {
        singleScanner.onDevicesUpdated = { [weak self] devices in
            guard let self else { return }
            self.singleDiscoveredDevices = devices.map { self.applyingAlias(to: $0) }
        }
        singleScanner.onTargetSignal = { [weak self] id, rssi in
            self?.handleSingleModeSignal(deviceId: id, rawRSSI: rssi)
        }
        singleScanner.onYieldedPassiveSignal = { [weak self] id, rssi in
            self?.handleYieldedPassiveSignal(deviceId: id, rawRSSI: rssi)
        }
        singleScanner.onLinkLost = { [weak self] id in
            guard let self else { return }
            let now = Date()
            if let yieldUntil = self.lanYieldedUntil[id], yieldUntil > now {
                DebugTrace.shared.log("BLE", "on_link_lost_ignored_yielded id=\(DebugTrace.shortId(id))")
                return
            }
            DebugTrace.shared.log("BLE", "on_link_lost id=\(DebugTrace.shortId(id))")
            var state = self.singleKeyStates[id] ?? SingleKeySignalState()
            state.linkLostAt = now
            self.singleKeyStates[id] = state
            if self.lanConflictDetectionEnabled && self.lanSignalRelayEnabled {
                self.lastLanHandoverTransitionAt = now
                self.lanCoordinator.requestImmediateRefresh()
            }
        }

        screenMonitor.cooldownSeconds = cooldownSeconds
        screenMonitor.strictManualLock = strictManualLock
        screenMonitor.onWakeAttempt = { [weak self] reason in
            self?.handleWakeAttempt(reason: reason)
        }
        screenMonitor.onCooldownSkipped = { [weak self] remaining in
            guard let self else { return }
            let labelKey = self.screenMonitor.isAutoLeaveCooldown ? "@log.cooldown.auto" : "@log.cooldown.manual"
            self.logEvent(
                key: "log.cooldown.skipped",
                category: .warn,
                args: [labelKey, String(format: "%.1f", remaining)]
            )
        }
        screenMonitor.onStrictManualLockBlocked = { [weak self] in
            self?.logEvent(key: "log.strict_manual_lock.blocked", category: .warn)
        }
        screenMonitor.onLockStateChanged = { [weak self] isLocked in
            self?.handleLockStateChanged(isLocked)
        }
    }

    /// 同步锁屏局域网让渡态下的纯被动近场监听开关：仅在锁屏 + 走近解锁开启 + 非免打扰 + 非严格手动锁 + 至少一把钥匙已武装时开启
    func syncLockedYieldedPassiveScan(lockedNow: Bool) {
        let allow = lockedNow
            && isApproachUnlockActive
            && !isInActiveQuietHours
            && !screenMonitor.isManualLockStrictlyBlocked
            && singleKeyStates.values.contains(where: { $0.isApproachArmed })
        singleScanner.setAllowPassiveScanWhileYielded(allow)
    }

    // MARK: - Lock State Transition

    func handleLockStateChanged(_ isLocked: Bool) {
        pendingWakeRetryUntil = nil
        for key in singleKeyStates.keys {
            singleKeyStates[key]?.linkLostAt = nil
        }
        wasPhonePresentInCurrentSession = false

        if isLocked {
            if isPaused && pauseUntilNextLock {
                logEvent(key: "log.pause.ended_on_lock", category: .info)
                resumeAutomation()
            }
            // 仅当由“离开自动锁屏”触发（15 秒内有效）、锁屏时蓝牙未见设备、或当前距离已在远端时立即进入“待走近唤醒”状态；
            // 若设备就放在桌边时手动锁屏或闲置进屏保，保持未武装，绝不原地自动亮屏反复解开
            let now = Date()
            var wasUnattendedApproachSession = false
            if let unlockAt = lastApproachUnlockCompletedAt {
                let elapsed = now.timeIntervalSince(unlockAt)
                if !userInteractedSinceApproachUnlock {
                    if elapsed >= 2.5 && screenMonitor.currentHardwareIdleSeconds < elapsed - 2.0 {
                        userInteractedSinceApproachUnlock = true
                    } else {
                        wasUnattendedApproachSession = true
                    }
                }
            }
            lastApproachUnlockCompletedAt = nil
            userInteractedSinceApproachUnlock = false
            suppressBorderlineApproachInCurrentLock = wasUnattendedApproachSession
            unattendedSuppressedAt = wasUnattendedApproachSession ? now : nil

            let policy = proximityPolicy
            let wasAutoLeave = lockedByAutoLeaveAt.map { now.timeIntervalSince($0) <= 15.0 } ?? false
            var anyArmed = false
            for dev in singleModeDevices {
                var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
                let keyAbsent = state.lastSeenAt.map { now.timeIntervalSince($0) > 15.0 } ?? true
                let keyFar = state.filteredRSSI.map { Double($0) <= policy.effectiveApproachAwayThreshold } ?? false
                let keyDeepFar = state.filteredRSSI.map { Double($0) <= policy.deepDepartureThreshold } ?? false
                state.isApproachArmed = wasAutoLeave || keyAbsent || keyFar
                state.hasConfirmedDeepDeparture = !wasUnattendedApproachSession && (keyAbsent || keyDeepFar)
                state.deepDepartureSince = nil
                state.approachAwaySince = nil
                state.consecutiveApproachHits = 0
                state.lastYieldedPassiveHitAt = nil
                state.linkLostAt = nil
                state.farWeakWhileLockedSince = nil
                state.hasReleasedWeakThisDeparture = false
                state.lockedLanProbeWindowStart = nil
                state.lastLanProbePeerRSSI = nil
                state.lastLanProbeRequestedAt = .distantPast
                singleKeyStates[dev.id] = state
                if state.isApproachArmed { anyArmed = true }
            }
            lockedByAutoLeaveAt = nil
            DebugTrace.shared.log(
                "LOCK",
                "locked wasAutoLeave=\(wasAutoLeave) unattendedSuppressed=\(wasUnattendedApproachSession) anyArmed=\(anyArmed) unlock=\(Int(rssiThreshold)) lock=\(Int(lockRssiThreshold))"
            )
            if isApproachUnlockActive {
                if wasUnattendedApproachSession {
                    logEvent(key: "log.approach.unattended_suppressed", category: .info)
                } else if anyArmed {
                    logEvent(key: "log.approach.ready_after_lock", category: .info)
                }
            }
        } else {
            DebugTrace.shared.log("LOCK", "unlocked")
            lockedByAutoLeaveAt = nil
            suppressBorderlineApproachInCurrentLock = false
            unattendedSuppressedAt = nil
            for key in singleKeyStates.keys {
                singleKeyStates[key]?.isApproachArmed = false
                singleKeyStates[key]?.hasConfirmedDeepDeparture = false
                singleKeyStates[key]?.deepDepartureSince = nil
                singleKeyStates[key]?.approachAwaySince = nil
                singleKeyStates[key]?.consecutiveApproachHits = 0
                singleKeyStates[key]?.lastYieldedPassiveHitAt = nil
                singleKeyStates[key]?.farWeakWhileLockedSince = nil
                singleKeyStates[key]?.hasReleasedWeakThisDeparture = false
                singleKeyStates[key]?.lockedLanProbeWindowStart = nil
                singleKeyStates[key]?.lastLanProbePeerRSSI = nil
                singleKeyStates[key]?.lastLanProbeRequestedAt = .distantPast
            }
            // 若应用启动时正处于锁屏态导致未完成新版钥匙串归属交接，解锁回桌面后自动补做一次
            prewarmKeychainAccessAfterBinaryChangeIfNeeded()
            // 手动解锁回桌面后，清理锁屏唤醒时残留的「屏幕已唤醒，等待蓝牙信号... / 设备距离偏远」提示文案
            clearStaleLockWakeEventTextIfNeeded()
        }
        resetAutoLockTracking()
        updateSingleRssiPollInterval()
        syncLockedYieldedPassiveScan(lockedNow: isLocked)
    }

    // MARK: - Multi-Key Aggregation & Watchdog

    func bestFreshFilteredSingleRSSI(now: Date = Date(), maxAge: TimeInterval = 15.0) -> Int? {
        var best: Int? = nil
        for dev in singleModeDevices {
            guard let state = singleKeyStates[dev.id],
                  let seen = state.lastSeenAt,
                  now.timeIntervalSince(seen) <= maxAge,
                  let rssi = state.filteredRSSI else { continue }
            if best == nil || rssi > best! {
                best = rssi
            }
        }
        return best
    }

    func bestFreshEffectiveSingleKey(now: Date = Date(), maxAge: TimeInterval = 6.0) -> (device: SingleModeDevice, rssi: Int)? {
        var best: (device: SingleModeDevice, rssi: Int)? = nil
        for dev in singleModeDevices {
            guard let state = singleKeyStates[dev.id],
                  let seen = state.lastSeenAt,
                  now.timeIntervalSince(seen) <= maxAge else { continue }
            let eff: Int
            if let f = state.filteredRSSI, let r = state.rawRSSI {
                eff = max(f, r)
            } else if let r = state.rawRSSI {
                eff = r
            } else if let f = state.filteredRSSI {
                eff = f
            } else {
                continue
            }
            if best == nil || eff > best!.rssi {
                best = (dev, eff)
            }
        }
        return best
    }

    func startSingleModeMonitoring() {
        singleKeyStates.removeAll()
        isAddingSingleDevice = false
        currentRSSI = nil
        rssiHistory.removeAll()
        pendingWakeRetryUntil = nil
        weakSignalSince = nil
        wasPhonePresentInCurrentSession = false
        lockedByAutoLeaveAt = nil
        suppressBorderlineApproachInCurrentLock = false
        unattendedSuppressedAt = nil
        isPhoneConnected = false

        let lockedAtLaunch = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        if lockedAtLaunch {
            // 锁屏态下启动/重启 App 时保守初始化为未武装，避免崩溃或更新重启瞬间直接解开用户原本手动锁着的屏；
            // 若手机确实已离开，后续 watchdog / 离开检测会自动武装，碰键鼠解锁不受影响
            for dev in singleModeDevices {
                var state = SingleKeySignalState()
                state.isApproachArmed = false
                singleKeyStates[dev.id] = state
            }
        }

        singleScanner.setDiscoveringNewDevices(false)
        singleScanner.setTargets(Set(singleModeDevices.map { $0.id }))
        singleScanner.start()
        syncLockedYieldedPassiveScan(lockedNow: lockedAtLaunch)
        if !singleModeDevices.isEmpty {
            startSingleWatchdog()
            if singleModeDevices.count > 1 {
                setEventText(
                    key: "status.monitoring_multi_keys",
                    [singleModeDevices[0].name, String(singleModeDevices.count)]
                )
            } else {
                setEventText(key: "status.monitoring", [singleModeDevices[0].name])
            }
        } else {
            setEventText(key: "status.scanning_nearby_devices")
        }
        updateSystemSleepAssertion()
        resetAutoLockTracking()
        syncLanCoordinatorKeys()
    }

    func startSingleWatchdog() {
        singleWatchdogTimer?.invalidate()
        guard !singleModeDevices.isEmpty else { return }
        singleWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkSingleModeWatchdog()
            }
        }
    }

    func checkSingleModeWatchdog() {
        guard !singleModeDevices.isEmpty else {
            singleWatchdogTimer?.invalidate()
            singleWatchdogTimer = nil
            return
        }
        let now = Date()
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()

        if activeLanRelayPeerName != nil, now.timeIntervalSince(lastLanRelayAcceptedAt) > 8.0 {
            activeLanRelayPeerName = nil
        }
        refreshLanYieldedTargets(now: now)
        lanCoordinator.checkConnectionHealth(now: now)
        syncLanCoordinatorKeys(now: now)

        // 多钥匙 OR 规则：只要任意一把钥匙最近有活跃信号，即未全部离开
        let freshestSilence: TimeInterval = singleModeDevices.compactMap { dev in
            singleKeyStates[dev.id]?.lastSeenAt.map { now.timeIntervalSince($0) }
        }.min() ?? 999

        if lockedNow {
            // 跨进/跨出夜间免亮屏时段时自动切换锁屏轮询档位（3.0s <-> 1.0s），无变化时内部直接 O(1) 返回
            updateSingleRssiPollInterval()
            // 每把钥匙独立检测静默/链路超时武装（如手机 A 放桌上充电，手表 B 带走后独立武装，带回 B 即自动亮屏解锁）
            var armedNewlyEnabled = false
            for dev in singleModeDevices {
                var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
                let keySilence = state.lastSeenAt.map { now.timeIntervalSince($0) } ?? 999
                // 锁屏下若超过 6 秒无信号，主动尝试自愈（前 30 秒每 6 秒自救一次，真正长时间离座后退避至每 20 秒）
                if keySilence >= 6.0 {
                    let recoveryInterval: TimeInterval = (keySilence < 30.0) ? 6.0 : 20.0
                    if now.timeIntervalSince(state.lastRecoveryAttemptAt) >= recoveryInterval {
                        state.lastRecoveryAttemptAt = now
                        let force = keySilence >= 8.0
                        DebugTrace.shared.log(
                            "WATCHDOG",
                            "locked_recover id=\(DebugTrace.shortId(dev.id)) silence=\(String(format: "%.1f", keySilence))s force=\(force) yielded=\(lanYieldedUntil[dev.id] != nil)"
                        )
                        singleScanner.recoverTarget(id: dev.id, forceReconnect: force)
                    }
                }
                let keyLinkLost = state.linkLostAt.map { now.timeIntervalSince($0) >= autoLockDelaySeconds } ?? false
                let keyLongSilent = keySilence >= 30.0
                if keyLongSilent || keyLinkLost {
                    // 消费一次 linkLostAt 后立即清零，杜绝后续每 2 秒 Watchdog 重复清空平滑器与 probe 冷却引发 10s 断连乒乓
                    if keyLinkLost {
                        state.linkLostAt = nil
                    }
                    let needsDepartureReset = state.filteredRSSI != nil
                        || state.smoother.sampleCount > 0
                        || state.farWeakWhileLockedSince != nil
                        || state.lastLanProbePeerRSSI != nil
                        || !state.isApproachArmed
                    if needsDepartureReset {
                        state.smoother.reset()
                        state.filteredRSSI = nil
                        state.hasConfirmedDeepDeparture = true
                        state.deepDepartureSince = nil
                        state.farWeakWhileLockedSince = nil
                        state.lastYieldedPassiveHitAt = nil
                        state.lockedLanProbeWindowStart = nil
                        state.lastLanProbePeerRSSI = nil
                        state.lastLanProbeRequestedAt = .distantPast
                    }
                    if !state.isApproachArmed {
                        state.isApproachArmed = true
                        state.approachAwaySince = nil
                        state.consecutiveApproachHits = 0
                        armedNewlyEnabled = true
                        DebugTrace.shared.log(
                            "WATCHDOG",
                            "locked_armed id=\(DebugTrace.shortId(dev.id)) silence=\(String(format: "%.1f", keySilence))s linkLost=\(keyLinkLost)"
                        )
                        logEvent(key: "log.approach.key_away", category: .lock, args: [dev.name])
                    }
                }
                singleKeyStates[dev.id] = state
            }
            if armedNewlyEnabled {
                syncLockedYieldedPassiveScan(lockedNow: true)
            }
            if suppressBorderlineApproachInCurrentLock {
                let suppressedElapsed = unattendedSuppressedAt.map { now.timeIntervalSince($0) } ?? 0
                if ProximityPolicy.shouldResetUnattendedSuppression(
                    continuousSilenceSeconds: freshestSilence,
                    suppressedElapsedSeconds: suppressedElapsed
                ) {
                    DebugTrace.shared.log(
                        "WATCHDOG",
                        "unattended_suppression_reset silence=\(String(format: "%.1f", freshestSilence))s elapsed=\(String(format: "%.1f", suppressedElapsed))s"
                    )
                    suppressBorderlineApproachInCurrentLock = false
                    unattendedSuppressedAt = nil
                }
            }
            if freshestSilence >= 30.0 {
                if isPhoneConnected {
                    isPhoneConnected = false
                    currentRSSI = nil
                }
            } else if let best = bestFreshFilteredSingleRSSI(now: now) {
                currentRSSI = best
            }
        } else {
            if let unlockAt = lastApproachUnlockCompletedAt, !userInteractedSinceApproachUnlock {
                let elapsed = now.timeIntervalSince(unlockAt)
                if elapsed >= 2.5 && screenMonitor.currentHardwareIdleSeconds < elapsed - 2.0 {
                    userInteractedSinceApproachUnlock = true
                }
            }
            let lanRelayActive = lanConflictDetectionEnabled && lanSignalRelayEnabled
            let hasSharedRelayPeer = lanRelayActive
                && lanConflicts.contains(where: { $0.peerRelayEnabled })
            let hasActiveRelayPeer = hasSharedRelayPeer
                && lanConflicts.contains(where: { $0.peerRelayEnabled && $0.peerHoldingActiveBLE })
            let sinceLanHandover = now.timeIntervalSince(lastLanHandoverTransitionAt)
            let inLanHandoverGrace = lanRelayActive
                && sinceLanHandover >= 0
                && sinceLanHandover < MacLanCoordinator.LanProbePolicy.handoverSilenceLockGraceSeconds
            let silenceLimit = max(autoLockDelaySeconds + 10.0, 15.0) + ((hasActiveRelayPeer || inLanHandoverGrace) ? 5.0 : 0.0)
            // 亮屏态下给 iOS 偶发链路超时留足至少 10 秒重连恢复宽限，避免坐桌边未移动时误锁再秒解抖动
            let linkLostGrace: TimeInterval = max(autoLockDelaySeconds, 10.0)

            // 亮屏预警自救：在触达 15 秒判离锁屏前（静默 >= 6.5 秒即介入），主动解除卡死的 .connecting/假在线并刷新扫描
            for dev in singleModeDevices {
                var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
                let keySilence = state.lastSeenAt.map { now.timeIntervalSince($0) } ?? 999
                if keySilence >= 6.5 {
                    let recoveryInterval: TimeInterval = (keySilence < silenceLimit) ? 5.0 : ((keySilence < 60.0) ? 10.0 : 20.0)
                    if now.timeIntervalSince(state.lastRecoveryAttemptAt) >= recoveryInterval {
                        state.lastRecoveryAttemptAt = now
                        singleKeyStates[dev.id] = state
                        DebugTrace.shared.log(
                            "WATCHDOG",
                            "unlocked_recover id=\(DebugTrace.shortId(dev.id)) silence=\(String(format: "%.1f", keySilence))s limit=\(String(format: "%.1f", silenceLimit))s yielded=\(lanYieldedUntil[dev.id] != nil)"
                        )
                        singleScanner.recoverTarget(id: dev.id, forceReconnect: true)
                    }
                }
            }

            // 多钥匙下，必须「所有已绑定钥匙」都已超时静默或链路断开/跌破锁屏线，才判定用户离开
            let allKeysGone = singleModeDevices.allSatisfy { dev in
                guard let state = singleKeyStates[dev.id] else { return true }
                let keySilence = state.lastSeenAt.map { now.timeIntervalSince($0) } ?? 999
                if keySilence >= silenceLimit { return true }
                if let lostAt = state.linkLostAt, now.timeIntervalSince(lostAt) >= linkLostGrace { return true }
                if let f = state.filteredRSSI, Double(f) < lockRssiThreshold, keySilence >= autoLockDelaySeconds { return true }
                return false
            }
            let anyKeyLinkLost = singleModeDevices.contains { dev in
                guard let lostAt = singleKeyStates[dev.id]?.linkLostAt else { return false }
                return now.timeIntervalSince(lostAt) >= linkLostGrace
            }
            let allKeysExplicitlyWeak = !singleModeDevices.contains { dev in
                guard let state = singleKeyStates[dev.id],
                      let f = state.filteredRSSI,
                      let lastSeen = state.lastSeenAt else { return false }
                return Double(f) >= lockRssiThreshold && now.timeIntervalSince(lastSeen) < 60.0
            }

            if allKeysGone {
                if MacLanCoordinator.LanProbePolicy.shouldDeferSilenceAutoLockForLanHandover(
                    lanRelayActive: lanRelayActive,
                    sinceHandoverTransition: sinceLanHandover,
                    allKeysExplicitlyWeak: allKeysExplicitlyWeak
                ) {
                    DebugTrace.shared.logThrottled(
                        key: "autolock.lan_handover_defer",
                        minInterval: 3.0,
                        category: "AUTOLOCK",
                        "defer_lan_handover elapsed=\(String(format: "%.1f", sinceLanHandover))s/\(String(format: "%.0f", MacLanCoordinator.LanProbePolicy.handoverSilenceLockGraceSeconds))s silence=\(String(format: "%.1f", freshestSilence))s"
                    )
                    return
                }
                if isPhoneConnected && freshestSilence >= silenceLimit {
                    isPhoneConnected = false
                    currentRSSI = nil
                }
                let neededIdle = proximityPolicy.requiredIdleSecondsForAutoLock
                var saverBlocked = false
                var idleNow: TimeInterval? = nil
                if isAutoLockActive && wasPhonePresentInCurrentSession {
                    saverBlocked = (leaveAction == .startScreenSaver
                        && (screenMonitor.isScreenSaverActive || MacScreenMonitor.isScreenSaverWindowOnScreen()))
                    if !saverBlocked {
                        idleNow = screenMonitor.currentHardwareIdleSeconds
                    }
                }
                if let idleNow, idleNow >= neededIdle {
                    if let deferReasonKey = autoLockDeferralReasonKey() {
                        DebugTrace.shared.logThrottled(
                            key: "autolock.gone_skip",
                            minInterval: 5.0,
                            category: "AUTOLOCK",
                            "deferred reason=\(deferReasonKey) linkLost=\(anyKeyLinkLost) silence=\(String(format: "%.1f", freshestSilence))s"
                        )
                        logAutoLockDeferredIfNeeded(deferReasonKey)
                        return
                    }
                    DebugTrace.shared.log(
                        "AUTOLOCK",
                        "trigger_all_gone linkLost=\(anyKeyLinkLost) silence=\(String(format: "%.1f", freshestSilence))s idle=\(String(format: "%.1f", idleNow))s"
                    )
                    for key in singleKeyStates.keys {
                        singleKeyStates[key]?.linkLostAt = nil
                    }
                    logEvent(key: anyKeyLinkLost ? "log.lock.link_lost" : "log.lock.all_keys_gone", category: .lock)
                    setEventText(key: "status.devices_left_screen_locked")
                    executeAutoLeaveLock()
                } else {
                    DebugTrace.shared.logThrottled(
                        key: "autolock.gone_skip",
                        minInterval: 5.0,
                        category: "AUTOLOCK",
                        "skip active=\(isAutoLockActive) wasPresent=\(wasPhonePresentInCurrentSession) saver=\(saverBlocked || (leaveAction == .startScreenSaver && (screenMonitor.isScreenSaverActive || MacScreenMonitor.isScreenSaverWindowOnScreen()))) idle=\(String(format: "%.1f", idleNow ?? screenMonitor.currentHardwareIdleSeconds))s needed=\(String(format: "%.1f", neededIdle))s"
                    )
                }
            } else if let best = bestFreshFilteredSingleRSSI(now: now) {
                currentRSSI = best
            }
        }
    }

    // MARK: - Signal Processing & Proximity Evaluation

    func handleSingleModeSignal(deviceId: UUID, rawRSSI: Int, isLanRelay: Bool = false) {
        guard let device = singleModeDevices.first(where: { $0.id == deviceId }) else { return }
        let now = Date()
        let policy = proximityPolicy
        var state = singleKeyStates[deviceId] ?? SingleKeySignalState()
        let prevRaw = state.rawRSSI
        // 从局域网中继切回本机真实 BLE 首包时重置平滑器，避免之前对端的远距离缓存拖慢本机近距首包解锁
        if !isLanRelay,
           let lastLocal = state.localLastSeenAt,
           now.timeIntervalSince(lastLocal) > 5.0 {
            DebugTrace.shared.log("SIG", "smoother_reset_local_return id=\(DebugTrace.shortId(deviceId)) raw=\(rawRSSI)")
            state.smoother.reset()
            state.farWeakWhileLockedSince = nil
        } else if !isLanRelay, state.localLastSeenAt == nil, state.filteredRSSI != nil {
            DebugTrace.shared.log("SIG", "smoother_reset_first_local id=\(DebugTrace.shortId(deviceId)) raw=\(rawRSSI)")
            state.smoother.reset()
            state.farWeakWhileLockedSince = nil
        }
        let filteredRSSI = state.smoother.filter(rawRSSI)
        state.rawRSSI = rawRSSI
        state.filteredRSSI = filteredRSSI
        state.lastSeenAt = now
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()

        DebugTrace.shared.logThrottled(
            key: "sig.\(deviceId).\(isLanRelay ? "lan" : "loc").\(lockedNow ? "L" : "U")",
            minInterval: lockedNow ? 3.0 : 6.0,
            category: "SIG",
            "id=\(DebugTrace.shortId(deviceId)) src=\(isLanRelay ? "lan" : "local") locked=\(lockedNow) raw=\(rawRSSI) filt=\(filteredRSSI) n=\(state.smoother.sampleCount) armed=\(state.isApproachArmed) deep=\(state.hasConfirmedDeepDeparture) supp=\(suppressBorderlineApproachInCurrentLock)"
        )

        if !isLanRelay {
            state.localLastSeenAt = now
            state.lastYieldedPassiveHitAt = nil
            state.lockedLanProbeWindowStart = nil
            if activeLanRelayPeerName != nil {
                activeLanRelayPeerName = nil
            }
            if let fp = MacLanCoordinator.fingerprint(for: device.name) {
                let isHoldingActiveBLE = singleScanner.isTargetConnected(deviceId)
                // 仅在真正持有活跃 GATT `.connected` 连接时才向同局域网宣称持主并转发 RSSI，
                // 避免未建连的单包被动扫描广播触发对端停扫让渡
                if isHoldingActiveBLE {
                    if !lastPublishedActiveLocalFPs.contains(fp) {
                        singleKeyStates[deviceId] = state
                        syncLanCoordinatorKeys(now: now)
                    }
                    lanCoordinator.publishLocalRSSI(fingerprint: fp, rssi: filteredRSSI)
                }

                // 同局域网共享主机「弱信号提早礼貌让贤」：
                // 仅当存在同局域网共享对端、本机确实持有活跃 BLE 连接（.connected）、未正在操作键鼠、且主机信号持续 2 秒弱于 max(锁屏线-2, 解锁线-2) 时，
                // 礼貌松手 3.5 秒并通知对端就近接管（15 秒冷却防乒乓，且 3.5s 远低于亮屏 15~20s 静默锁屏线）
                let hasSharedPeer = lanConflictDetectionEnabled
                    && lanSignalRelayEnabled
                    && lanConflicts.contains(where: { $0.peerRelayEnabled })
                let handoverThreshold = MacLanCoordinator.LanProbePolicy.activeWeakHandoverThreshold(
                    unlockThreshold: rssiThreshold,
                    lockThreshold: lockRssiThreshold
                )
                let activelyUsing = !lockedNow && screenMonitor.currentHardwareIdleSeconds < 3.0
                if MacLanCoordinator.LanProbePolicy.shouldTriggerActiveWeakHandover(
                    isScreenLocked: lockedNow,
                    hasSharedPeer: hasSharedPeer,
                    isHoldingActiveBLE: isHoldingActiveBLE,
                    isUserActivelyTypingOrMoving: activelyUsing,
                    filteredRSSI: filteredRSSI,
                    unlockThreshold: rssiThreshold,
                    lockThreshold: lockRssiThreshold
                ) {
                    if let since = state.weakForLanHandoverSince {
                        if now.timeIntervalSince(since) >= MacLanCoordinator.LanProbePolicy.weakHandoverDurationSeconds
                            && now.timeIntervalSince(state.lastLanHandoverAt) >= MacLanCoordinator.LanProbePolicy.weakHandoverCooldownSeconds {
                            state.weakForLanHandoverSince = nil
                            state.lastLanHandoverAt = now
                            lastLanHandoverTransitionAt = now
                            DebugTrace.shared.log(
                                "LAN",
                                "active_weak_handover_yield id=\(DebugTrace.shortId(deviceId)) filt=\(filteredRSSI) < thresh=\(Int(handoverThreshold))"
                            )
                            lanCoordinator.publishLocalKeyYield(fingerprint: fp)
                            lanYieldedUntil[deviceId] = now.addingTimeInterval(MacLanCoordinator.LanProbePolicy.politeYieldDurationSeconds)
                            refreshLanYieldedTargets(now: now)
                        }
                    } else {
                        state.weakForLanHandoverSince = now
                    }
                } else {
                    state.weakForLanHandoverSince = nil
                }
            }

            // 锁屏后跨房间远距离弱信号主动放手（仅在确实处于 .connected 持主态且本次离开触发 1 次，避免未建连误触发或单机反复断连）
            let holdingForWeakRelease = singleScanner.isTargetConnected(deviceId)
            if lockedNow && holdingForWeakRelease && Double(filteredRSSI) <= policy.farWeakReleaseThreshold {
                if !state.hasReleasedWeakThisDeparture {
                    if let since = state.farWeakWhileLockedSince {
                        if now.timeIntervalSince(since) >= 5.0 {
                            state.hasReleasedWeakThisDeparture = true
                            state.farWeakWhileLockedSince = nil
                            singleKeyStates[deviceId] = state
                            singleScanner.releaseWeakConnectionForHandover(id: deviceId, reconnectDelay: 4.0)
                        }
                    } else {
                        state.farWeakWhileLockedSince = now
                    }
                }
            } else if !holdingForWeakRelease || Double(filteredRSSI) >= lockRssiThreshold {
                state.farWeakWhileLockedSince = nil
                if Double(filteredRSSI) >= lockRssiThreshold {
                    state.hasReleasedWeakThisDeparture = false
                }
            }
        }
        state.lastRecoveryAttemptAt = .distantPast
        if state.linkLostAt != nil,
           Double(max(rawRSSI, filteredRSSI)) >= lockRssiThreshold
            || (!isLanRelay && lockedNow && state.isApproachArmed) {
            state.linkLostAt = nil
        }

        // 走近趋势快测：锁屏待解锁状态下若信号相对上一包快速回升 >= 6 dB（但尚未触达解锁线），
        // 0.5 秒后主动补测一次 readRSSI()，压短揣兜/快步回桌解锁延迟
        if !isLanRelay,
           lockedNow,
           let prev = prevRaw,
           (rawRSSI - prev) >= 6,
           Double(max(rawRSSI, filteredRSSI)) < policy.effectiveApproachUnlockThreshold(
               hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
               suppressedBorderline: suppressBorderlineApproachInCurrentLock
           ),
           (isApproachUnlockActive && state.isApproachArmed) || pendingWakeRetryUntil != nil,
           now.timeIntervalSince(state.lastTrendProbeAt) >= 0.8 {
            state.lastTrendProbeAt = now
            DebugTrace.shared.log("SIG", "trend_probe id=\(DebugTrace.shortId(deviceId)) prev=\(prev) raw=\(rawRSSI) -> readRSSI(0.5s)")
            singleScanner.readRSSISoon(after: 0.5, for: deviceId)
        }

        singleKeyStates[deviceId] = state

        // 多钥匙聚合：取所有活跃钥匙中信号最强者用于曲线显示、状态栏与离桌判断
        let aggregateFiltered = bestFreshFilteredSingleRSSI(now: now) ?? filteredRSSI
        currentRSSI = aggregateFiltered
        recordRSSISample(aggregateFiltered)

        if !isPhoneConnected {
            isPhoneConnected = true
            if !lockedNow {
                setEventText(key: "status.nearby", [device.name])
            }
        }

        if lockedNow {
            let effective = max(rawRSSI, filteredRSSI)
            // 1. 若用户刚按过键鼠正在等蓝牙信号包，任意一把钥匙达标即刻解锁（严格遵守主开关、严格手动锁屏及冷却期保护）
            if let retryUntil = pendingWakeRetryUntil {
                if now <= retryUntil,
                   isInputUnlockActive,
                   !screenMonitor.isManualLockStrictlyBlocked,
                   screenMonitor.remainingCooldownSeconds <= 0 {
                    if Double(effective) >= rssiThreshold {
                        pendingWakeRetryUntil = nil
                        performSingleModeUnlock(rssi: effective, deviceName: device.name, isApproachWake: false)
                        return
                    }
                } else if now > retryUntil || !isInputUnlockActive || screenMonitor.isManualLockStrictlyBlocked {
                    pendingWakeRetryUntil = nil
                }
            }
            // 2. 每把钥匙独立评估「离开 → 走近自动亮屏解锁」
            evaluateSingleKeyApproachUnlock(
                device: device,
                rawRSSI: rawRSSI,
                filteredRSSI: filteredRSSI,
                effectiveRSSI: effective,
                isLanRelay: isLanRelay
            )
        } else {
            if Double(aggregateFiltered) >= lockRssiThreshold {
                wasPhonePresentInCurrentSession = true
            }
            // 多钥匙防误锁：只要任意一把钥匙信号仍 >= 锁屏阈值，aggregateFiltered 就 >= 锁屏阈值，绝不误锁
            evaluateAutoLock(rssi: aggregateFiltered)
        }
    }

    /// 多钥匙独立评估「离开 → 走近自动亮屏解锁」：
    /// 留在桌边充电的设备 A 不会误触发，而随身带走的设备 B 离开后再走近即可独立触发亮屏解锁；
    /// 局域网中继信号（isLanRelay == true）仅用于同步离桌武装态，绝不直接触发「靠近自动亮屏」，杜绝跨机串台亮屏。
    private func evaluateSingleKeyApproachUnlock(
        device: SingleModeDevice,
        rawRSSI: Int,
        filteredRSSI: Int,
        effectiveRSSI: Int,
        isLanRelay: Bool
    ) {
        guard isApproachUnlockActive,
              hasActivePairedDevice,
              hasPassword else {
            return
        }
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        guard lockedNow else { return }

        let policy = proximityPolicy
        var state = singleKeyStates[device.id] ?? SingleKeySignalState()
        let now = Date()

        // 深度离开判定去毛刺：需平滑信号持续跌破深度离开线满 3 秒，才确认人已真正远离（防单包毛刺提前解除滞回保护）。
        // 设计说明（有意行为，勿随意重排）：
        // - 当钥匙尚未武装（!state.isApproachArmed）时，允许 LAN 中继包推进离桌武装与深度离开判定并写回 singleKeyStates，
        //   使同桌从机在未持主蓝牙时也能同步进入待走近武装态；
        // - 一旦钥匙已武装，后续进入下方 `guard !isLanRelay` 早退分支：若本机已有新鲜本地 BLE 信号（hasFreshLocal == true），
        //   刻意不写回 state（丢弃 LAN 包对本机 deepDeparture/hits 的修改），避免对端弱信号污染本机真实近场判定。
        if Double(filteredRSSI) <= policy.deepDepartureThreshold {
            if let since = state.deepDepartureSince {
                if !state.hasConfirmedDeepDeparture && now.timeIntervalSince(since) >= 3.0 {
                    state.hasConfirmedDeepDeparture = true
                    DebugTrace.shared.log(
                        "APPROACH",
                        "deep_departure_confirmed id=\(DebugTrace.shortId(device.id)) filt=\(filteredRSSI) <= \(Int(policy.deepDepartureThreshold))"
                    )
                }
            } else {
                state.deepDepartureSince = now
            }
        } else {
            state.deepDepartureSince = nil
        }

        if !state.isApproachArmed {
            var armedNewlyEnabled = false
            if Double(effectiveRSSI) <= policy.effectiveApproachAwayThreshold {
                if let since = state.approachAwaySince {
                    if now.timeIntervalSince(since) >= autoLockDelaySeconds {
                        state.isApproachArmed = true
                        state.approachAwaySince = nil
                        state.consecutiveApproachHits = 0
                        armedNewlyEnabled = true
                        logEvent(key: "log.approach.key_sustained_away", category: .lock, args: [device.name, String(effectiveRSSI)])
                    }
                } else {
                    state.approachAwaySince = now
                }
            } else {
                state.approachAwaySince = nil
            }
            singleKeyStates[device.id] = state
            if armedNewlyEnabled {
                syncLockedYieldedPassiveScan(lockedNow: true)
            }
            return
        }

        // 防跨机串台亮屏：「靠近自动亮屏」仅认本机真实 BLE 测距；对端局域网信号只用于亮屏防误锁、离桌同步与主动触碰键鼠秒解
        guard !isLanRelay else {
            DebugTrace.shared.logThrottled(
                key: "approach.lan.\(device.id)",
                minInterval: 4.0,
                category: "APPROACH",
                "skip id=\(DebugTrace.shortId(device.id)) reason=lan_relay eff=\(effectiveRSSI)"
            )
            // 若本机无新鲜本地 BLE 信号才清零待确认计数；有新鲜本地 BLE 时绝不让 LAN 转发误伤本机走近确认
            let hasFreshLocal = state.localLastSeenAt.map { now.timeIntervalSince($0) < 4.0 } ?? false
            if !hasFreshLocal {
                state.consecutiveApproachHits = 0
                singleKeyStates[device.id] = state
            }
            return
        }

        // 严格手动锁屏模式或冷却期内暂不触发
        guard !screenMonitor.isManualLockStrictlyBlocked,
              screenMonitor.remainingCooldownSeconds <= 0 else {
            DebugTrace.shared.logThrottled(
                key: "approach.guard.\(device.id)",
                minInterval: 3.0,
                category: "APPROACH",
                "skip id=\(DebugTrace.shortId(device.id)) reason=strict_or_cooldown strict=\(screenMonitor.isManualLockStrictlyBlocked) cd=\(String(format: "%.1f", screenMonitor.remainingCooldownSeconds))s"
            )
            singleKeyStates[device.id] = state
            return
        }

        let targetRSSI = policy.effectiveApproachUnlockThreshold(
            hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
            suppressedBorderline: suppressBorderlineApproachInCurrentLock
        )
        if Double(effectiveRSSI) >= targetRSSI {
            if isApproachBlockedByQuietHours() {
                DebugTrace.shared.logThrottled(
                    key: "approach.quiet.\(device.id)",
                    minInterval: 10.0,
                    category: "APPROACH",
                    "skip id=\(DebugTrace.shortId(device.id)) reason=quiet_hours eff=\(effectiveRSSI) target=\(Int(targetRSSI))"
                )
                state.consecutiveApproachHits = 0
                singleKeyStates[device.id] = state
                return
            }
            // 瞬时命中条件（避免白等 iOS 锁屏 1.05s BLE 连接间隔，同时阻止 smoother.reset() 后首包边缘毛刺误触发）：
            // 1) 信号超过阈值 +4 dB；或
            // 2) 平滑器已累计 >= 2 包，且原始信号与平滑滤波值双双达到阈值
            let instantHit = ProximityPolicy.shouldInstantHitApproach(
                rawRSSI: rawRSSI,
                filteredRSSI: filteredRSSI,
                effectiveRSSI: effectiveRSSI,
                targetRSSI: targetRSSI,
                sampleCount: state.smoother.sampleCount
            )
            state.consecutiveApproachHits += instantHit ? 2 : 1
            if state.consecutiveApproachHits == 1 {
                DebugTrace.shared.log(
                    "APPROACH",
                    "hit1_wait_confirm id=\(DebugTrace.shortId(device.id)) raw=\(rawRSSI) filt=\(filteredRSSI) eff=\(effectiveRSSI) target=\(Int(targetRSSI)) n=\(state.smoother.sampleCount)"
                )
                singleKeyStates[device.id] = state
                singleScanner.readRSSISoon(after: 0.3, for: device.id)
            } else if state.consecutiveApproachHits >= 2 {
                DebugTrace.shared.log(
                    "APPROACH",
                    "trigger_unlock id=\(DebugTrace.shortId(device.id)) raw=\(rawRSSI) filt=\(filteredRSSI) eff=\(effectiveRSSI) target=\(Int(targetRSSI)) instant=\(instantHit) n=\(state.smoother.sampleCount) deep=\(state.hasConfirmedDeepDeparture) supp=\(suppressBorderlineApproachInCurrentLock)"
                )
                // 消费本轮所有钥匙的武装状态，防止另一把钥匙在解锁瞬间重复触发
                for key in singleKeyStates.keys {
                    singleKeyStates[key]?.isApproachArmed = false
                    singleKeyStates[key]?.hasConfirmedDeepDeparture = false
                    singleKeyStates[key]?.deepDepartureSince = nil
                    singleKeyStates[key]?.approachAwaySince = nil
                    singleKeyStates[key]?.consecutiveApproachHits = 0
                    singleKeyStates[key]?.lastYieldedPassiveHitAt = nil
                }
                syncLockedYieldedPassiveScan(lockedNow: true)

                let saverActive = screenMonitor.isScreenSaverActive || MacScreenMonitor.isScreenSaverWindowOnScreen()
                pendingWakeReason = saverActive ? "approach_screensaver" : "approach_wake"
                performSingleModeUnlock(rssi: effectiveRSSI, deviceName: device.name, isApproachWake: true)
            }
        } else {
            DebugTrace.shared.logThrottled(
                key: "approach.below.\(device.id)",
                minInterval: 3.0,
                category: "APPROACH",
                "skip id=\(DebugTrace.shortId(device.id)) reason=below_target raw=\(rawRSSI) filt=\(filteredRSSI) eff=\(effectiveRSSI) target=\(Int(targetRSSI)) deep=\(state.hasConfirmedDeepDeparture) supp=\(suppressBorderlineApproachInCurrentLock)"
            )
            state.consecutiveApproachHits = 0
            singleKeyStates[device.id] = state
        }
    }

    // MARK: - Unlock Dispatch

    private func performSingleModeUnlock(rssi: Int, deviceName: String? = nil, isApproachWake: Bool) {
        let fromScreenSaver = (pendingWakeReason == "screensaver_input"
            || pendingWakeReason == "screensaver_wake"
            || pendingWakeReason == "approach_screensaver")
            || screenMonitor.isScreenSaverActive
            || MacScreenMonitor.isScreenSaverWindowOnScreen()
        let wakeAt = isApproachWake ? nil : screenMonitor.lastWakeInputAt
        let usedKeyboard = isApproachWake ? false : screenMonitor.lastWakeUsedKeyboard
        let usedEnterKey = isApproachWake ? false : screenMonitor.lastWakeUsedEnterKey
        pendingWakeReason = nil

        let keyLabel = deviceName.map { "\($0) · " } ?? ""
        if isApproachWake {
            screenMonitor.suppressInputTrigger()
            logEvent(key: "log.unlock.approach_start", category: .info, args: [keyLabel, String(rssi)])
        } else {
            logEvent(key: "log.unlock.input_start", category: .info, args: [keyLabel, String(rssi)])
        }

        let unlockStartedAt = Date()
        let started = MacUnlocker.wakeAndUnlock(
            fromScreenSaver: fromScreenSaver,
            usedKeyboardToWake: usedKeyboard,
            usedEnterKeyToWake: usedEnterKey,
            wakeInputAt: wakeAt,
            programmaticWake: isApproachWake,
            completion: { [weak self] unlocked, attempt in
                Task { @MainActor in
                    guard let self else { return }
                    if unlocked {
                        if attempt > 0 {
                            if isApproachWake {
                                self.lastApproachUnlockCompletedAt = Date()
                                self.userInteractedSinceApproachUnlock = false
                            } else {
                                self.lastApproachUnlockCompletedAt = nil
                                self.userInteractedSinceApproachUnlock = true
                            }
                            self.recordDesktopUnlockStat(firstRound: attempt <= 1)
                            self.triggerReturnShortcutIfConfigured()
                            let elapsed = Date().timeIntervalSince(unlockStartedAt)
                            let modeKey = attempt <= 1 ? "@log.unlock.tag.first_round" : "@log.unlock.tag.retry_round"
                            self.setEventText(key: "status.auto_unlocked_dbm", [String(rssi)])
                            self.logEvent(key: "log.unlock.success", category: .unlock, args: [modeKey, String(format: "%.1f", elapsed)])
                        } else {
                            // attempt == 0 表示开始输入前桌面已处于解锁状态（如用户抢先手动解锁），不计入自动解锁统计也不触发快捷指令
                            self.lastApproachUnlockCompletedAt = nil
                            self.userInteractedSinceApproachUnlock = true
                            DebugTrace.shared.log("UNLOCK", "already_unlocked_skip_stats")
                        }
                    } else {
                        self.setEventText(key: "status.unlock_failed_check_password_or")
                        self.logEvent(key: "log.unlock.failed", category: .warn)
                    }
                }
            }
        )
        if !started {
            setEventText(key: "status.unlock_failed_no_saved_login")
        }
    }

    func handleWakeAttempt(reason: String) {
        guard isInputUnlockActive, !screenMonitor.isManualLockStrictlyBlocked else { return }
        let freshBest = bestFreshEffectiveSingleKey(maxAge: 6.0)
        if (reason == "screen_wake" || reason == "system_wake") && isInActiveQuietHours {
            DebugTrace.shared.log(
                "WAKE",
                "quiet_hours_passive_wake reason=\(reason) idle=\(String(format: "%.1f", screenMonitor.currentHardwareIdleSeconds))s freshBest=\(freshBest.map { String($0.rssi) } ?? "nil")"
            )
        }
        DebugTrace.shared.log(
            "WAKE",
            "attempt reason=\(reason) freshBest=\(freshBest.map { String($0.rssi) } ?? "nil") thresh=\(Int(rssiThreshold)) yielded=\(lanYieldedUntil.count)"
        )
        let signalArg = freshBest.map { "\($0.rssi) dBm" } ?? "@log.wake.signal_none"
        logEvent(key: "log.wake.detected", category: .info, args: [reason, signalArg])
        guard !singleModeDevices.isEmpty else {
            setEventText(key: "status.select_a_bluetooth_device_first")
            return
        }
        guard hasPassword else {
            setEventText(key: "status.wake_detected_but_no_password")
            return
        }
        pendingWakeReason = reason
        if let best = freshBest {
            if Double(best.rssi) >= rssiThreshold {
                performSingleModeUnlock(rssi: best.rssi, deviceName: best.device.name, isApproachWake: false)
            } else {
                // 信号刚好差一点：给 3 秒重试窗口并立即向所有钥匙补读一次，任意钥匙达标即自动解锁
                pendingWakeRetryUntil = Date().addingTimeInterval(3.0)
                singleScanner.readRSSINow()
                lanCoordinator.requestImmediateRefresh()
                setEventText(key: "log.wake.too_far", [best.device.name, String(best.rssi), String(Int(rssiThreshold))])
                logEvent(key: "log.wake.too_far", category: .warn, args: [best.device.name, String(best.rssi), String(Int(rssiThreshold))])
            }
        } else {
            pendingWakeRetryUntil = Date().addingTimeInterval(5.0)
            // 若暂无 6 秒内新鲜信号，同时向局域网共享对端请求立即回传，并解除让渡让本机 BLE 立刻补扫抢连
            if !lanYieldedUntil.isEmpty {
                lanYieldedUntil.removeAll()
                singleScanner.setLanYieldedTargets([])
            }
            lanCoordinator.requestImmediateRefresh()
            singleScanner.readRSSINow()
            setEventText(key: "status.screen_awake_waiting_for_ble")
        }
    }

    // MARK: - Auto-Lock & Power Assertion

    /// 开启“走近自动解锁”时，允许显示器正常息屏与进屏保，但防止 Mac 主机进入深度 CPU 挂起，确保随时走近都能秒亮屏
    func updateSystemSleepAssertion() {
        let shouldHold = isApproachUnlockActive && hasActivePairedDevice && hasPassword
        if shouldHold && systemSleepAssertionID == 0 {
            var id: IOPMAssertionID = 0
            let kr = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Owlock Approach Auto-Unlock" as CFString,
                &id
            )
            if kr == kIOReturnSuccess {
                systemSleepAssertionID = id
            }
        } else if !shouldHold && systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
            systemSleepAssertionID = 0
        }
    }

    func resetAutoLockTracking() {
        weakSignalSince = nil
    }

    /// 检查是否因看剧/会议/演示（阻止息屏断言）或正在播放声音而暂缓自动锁屏
    private func autoLockDeferralReasonKey() -> String? {
        if preventLockOnDisplayAssertion && MacSystemGuard.isDisplaySleepPreventedByOtherApps() {
            return "log.lock.deferred_display"
        }
        if preventLockOnAudioPlayback && MacSystemGuard.isAudioOutputActive() {
            return "log.lock.deferred_audio"
        }
        return nil
    }

    private func logAutoLockDeferredIfNeeded(_ reasonKey: String) {
        let now = Date()
        guard now.timeIntervalSince(lastAutoLockDeferLogAt) >= 60.0 else { return }
        lastAutoLockDeferLogAt = now
        logEvent(key: reasonKey, category: .warn)
    }

    /// 夜间免亮屏时段检查：仅抑制靠近自动亮屏，不影响碰键鼠解锁；日志每 10 分钟最多记录一次
    private func isApproachBlockedByQuietHours() -> Bool {
        guard quietHoursEnabled,
              MacQuietHours.isInQuietWindow(startHour: quietStartHour, endHour: quietEndHour) else {
            return false
        }
        let now = Date()
        if now.timeIntervalSince(lastQuietHoursSkipLogAt) >= 600.0 {
            lastQuietHoursSkipLogAt = now
            logEvent(
                key: "log.quiet_hours.skipped",
                category: .info,
                args: [MacQuietHours.formatHour(quietStartHour), MacQuietHours.formatHour(quietEndHour)]
            )
        }
        return true
    }

    /// 统一执行离开自动锁屏：原子复位本轮在场标记并记录时间戳（15 秒内有效），按偏好先暂停媒体，再执行设定的离开动作并触发快捷指令
    private func executeAutoLeaveLock() {
        wasPhonePresentInCurrentSession = false
        weakSignalSince = nil
        lockedByAutoLeaveAt = Date()
        if pauseMediaOnLeaveLock {
            MacSystemGuard.pauseMediaPlayback()
        }
        recordAutoLockStat()
        let leaveName = leaveShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leaveName.isEmpty {
            MacShortcutsRunner.runShortcut(named: leaveName)
            logEvent(key: "log.shortcut.leave", category: .info, args: [leaveName])
        }
        let action = leaveAction
        screenMonitor.markAutoLeaveLock()
        MacUnlocker.performLeaveAction(action)

        // 离开锁屏结果复核（仅非屏保动作）：私有锁屏 API 偶发静默失败时，2 秒后若屏幕仍未锁定、
        // 键鼠依然空闲且全部钥匙均未回到安全范围内，则最多补锁 1 次并记录告警，避免整夜未锁
        if action != .startScreenSaver {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                guard !MacScreenMonitor.queryCurrentLockState(),
                      !self.screenMonitor.isScreenLocked,
                      self.isAutoLockActive else { return }
                let idleNow = self.screenMonitor.currentHardwareIdleSeconds
                guard idleNow >= self.proximityPolicy.requiredIdleSecondsForAutoLock else { return }
                let now = Date()
                let anyKeyBackInRange = self.singleModeDevices.contains { dev in
                    guard let state = self.singleKeyStates[dev.id],
                          let lastSeen = state.lastSeenAt,
                          now.timeIntervalSince(lastSeen) <= 8.0,
                          let f = state.filteredRSSI else { return false }
                    return Double(f) >= self.lockRssiThreshold
                }
                guard !anyKeyBackInRange else { return }
                DebugTrace.shared.log(
                    "AUTOLOCK",
                    "verify_retry action=\(action.rawValue) idle=\(String(format: "%.1f", idleNow))s"
                )
                self.logEvent(key: "log.lock.verify_retry", category: .warn)
                self.screenMonitor.markAutoLeaveLock()
                MacUnlocker.performLeaveAction(action)
            }
        }
    }

    private func evaluateAutoLock(rssi: Int) {
        guard isAutoLockActive,
              wasPhonePresentInCurrentSession,
              !screenMonitor.isScreenLocked,
              !MacScreenMonitor.queryCurrentLockState(),
              !(leaveAction == .startScreenSaver && (screenMonitor.isScreenSaverActive || MacScreenMonitor.isScreenSaverWindowOnScreen())) else {
            weakSignalSince = nil
            return
        }
        if Double(rssi) < lockRssiThreshold {
            let now = Date()
            let neededIdle = proximityPolicy.requiredIdleSecondsForAutoLock
            if weakSignalSince == nil {
                weakSignalSince = now
                DebugTrace.shared.logThrottled(
                    key: "autolock.weak",
                    minInterval: 3.0,
                    category: "AUTOLOCK",
                    "rssi=\(rssi) < lock=\(Int(lockRssiThreshold)) elapsed=0.0s/\(String(format: "%.1f", autoLockDelaySeconds))s idle=\(String(format: "%.1f", screenMonitor.currentHardwareIdleSeconds))s/\(String(format: "%.1f", neededIdle))s"
                )
            } else if let since = weakSignalSince {
                let elapsed = now.timeIntervalSince(since)
                let idleNow = (elapsed >= autoLockDelaySeconds) ? screenMonitor.currentHardwareIdleSeconds : nil
                if let idleNow, idleNow >= neededIdle {
                    if let deferReasonKey = autoLockDeferralReasonKey() {
                        DebugTrace.shared.logThrottled(
                            key: "autolock.weak",
                            minInterval: 3.0,
                            category: "AUTOLOCK",
                            "deferred reason=\(deferReasonKey) rssi=\(rssi) < lock=\(Int(lockRssiThreshold)) elapsed=\(String(format: "%.1f", elapsed))s/\(String(format: "%.1f", autoLockDelaySeconds))s idle=\(String(format: "%.1f", idleNow))s/\(String(format: "%.1f", neededIdle))s"
                        )
                        logAutoLockDeferredIfNeeded(deferReasonKey)
                        return
                    }
                    DebugTrace.shared.log(
                        "AUTOLOCK",
                        "trigger_weak rssi=\(rssi) < lock=\(Int(lockRssiThreshold)) elapsed=\(String(format: "%.1f", elapsed))s idle=\(String(format: "%.1f", idleNow))s"
                    )
                    weakSignalSince = nil
                    logEvent(key: "log.lock.weak_signal", category: .lock, args: [String(rssi), String(Int(lockRssiThreshold))])
                    setEventText(key: "status.left_desk_dbm_screen_locked", [String(rssi)])
                    executeAutoLeaveLock()
                } else {
                    DebugTrace.shared.logThrottled(
                        key: "autolock.weak",
                        minInterval: 3.0,
                        category: "AUTOLOCK",
                        "rssi=\(rssi) < lock=\(Int(lockRssiThreshold)) elapsed=\(String(format: "%.1f", elapsed))s/\(String(format: "%.1f", autoLockDelaySeconds))s idle=\(String(format: "%.1f", idleNow ?? screenMonitor.currentHardwareIdleSeconds))s/\(String(format: "%.1f", neededIdle))s"
                    )
                }
            }
        } else {
            if let since = weakSignalSince {
                DebugTrace.shared.log(
                    "AUTOLOCK",
                    "weak_recovered rssi=\(rssi) >= lock=\(Int(lockRssiThreshold)) after=\(String(format: "%.1f", Date().timeIntervalSince(since)))s"
                )
                weakSignalSince = nil
            }
        }
    }
}
