import Foundation

extension MacAppController {
    // MARK: - LAN Coordinator Wiring

    func bindLanCoordinatorCallbacks() {
        lanPairedPeers = lanCoordinator.allPairedPeers()
        lanDiscoveredPeers = lanCoordinator.allDiscoveredPeers()

        lanCoordinator.onConflictsChanged = { [weak self] conflicts in
            guard let self else { return }
            let previousConflicts = self.lanConflicts
            let hadYieldedTargets = !self.lanYieldedUntil.isEmpty
            self.lanConflicts = conflicts
            if self.lanConflictDetectionEnabled && self.lanSignalRelayEnabled,
               MacLanCoordinator.LanProbePolicy.didActiveRelayPeerDrop(
                   previous: previousConflicts,
                   current: conflicts,
                   hadYieldedTargets: hadYieldedTargets
               ) {
                self.lastLanHandoverTransitionAt = Date()
                let prevActive = previousConflicts.filter { ($0.peerRelayEnabled && $0.peerHoldingActiveBLE) || $0.isActivelyRelaying }.count
                let currActive = conflicts.filter { ($0.peerRelayEnabled && $0.peerHoldingActiveBLE) || $0.isActivelyRelaying }.count
                DebugTrace.shared.log(
                    "LAN",
                    "handover_grace_peer_drop prevActive=\(prevActive) currActive=\(currActive) yielded=\(hadYieldedTargets)"
                )
            }
            if conflicts.isEmpty {
                self.dismissedLanConflictSignature = nil
                self.activeLanRelayPeerName = nil
                self.lanYieldedUntil.removeAll()
                self.singleScanner.setLanYieldedTargets([])
            }
        }
        lanCoordinator.onDiscoveredPeersChanged = { [weak self] peers in
            self?.lanDiscoveredPeers = peers
        }
        lanCoordinator.onPairedPeersChanged = { [weak self] paired in
            self?.lanPairedPeers = paired
        }
        lanCoordinator.onPairingStateChanged = { [weak self] code, expiresAt in
            self?.lanHostingPairingCode = code
            self?.lanHostingPairingExpiresAt = expiresAt
        }
        lanCoordinator.onPairingCompleted = { [weak self] peerHostName in
            guard let self else { return }
            self.lanPairingFeedbackIsError = false
            self.lanPairingFeedbackText = self.appLanguage.f("settings.lan_pair_success", peerHostName)
        }
        lanCoordinator.onPeerHostNamesChanged = { [weak self] names in
            self?.singleScanner.setExcludedLanMacNames(names)
        }
        lanCoordinator.onRelayedRSSI = { [weak self] fingerprint, rssi, peerHostName, peerId in
            self?.handleLanRelayedRSSI(fingerprint: fingerprint, rssi: rssi, peerHostName: peerHostName, peerId: peerId)
        }
        lanCoordinator.onRelayedLost = { [weak self] fingerprint, peerHostName in
            self?.handleLanRelayedLost(fingerprint: fingerprint, peerHostName: peerHostName)
        }
        lanCoordinator.onPeerYieldedBLE = { [weak self] fingerprint, peerHostName in
            self?.handleLanPeerYieldedBLE(fingerprint: fingerprint, peerHostName: peerHostName)
        }
        lanCoordinator.onPeerRequestedBLEProbe = { [weak self] fingerprint, peerHostName in
            self?.handleLanPeerRequestedBLEProbe(fingerprint: fingerprint, peerHostName: peerHostName)
        }
        lanCoordinator.onDiagnosticEvent = { [weak self] key, args, isWarn in
            self?.logEvent(key: key, category: isWarn ? .warn : .info, args: args)
        }
        lanCoordinator.configure(
            discoveryEnabled: lanConflictDetectionEnabled,
            relayEnabled: lanSignalRelayEnabled
        )
    }

    // MARK: - LAN Conflict Notice & Signal Relay Coordination

    func dismissLanConflictNotice(_ notice: MacLanCoordinator.ConflictNotice) {
        dismissedLanConflictSignature = notice.signature
    }

    func enableLanSignalRelayFromBanner() {
        lanConflictDetectionEnabled = true
        lanSignalRelayEnabled = true
        dismissedLanConflictSignature = nil
        logEvent(key: "log.lan.relay_enabled", category: .info)
    }

    /// 返回因使用通用名（如 iPhone / Apple Watch / iPad）或与本机其他已绑定钥匙重名而无法参与局域网共享的设备名称列表
    var lanExcludedKeyWarningNames: [String] {
        let ambiguous = ambiguousLocalFingerprints()
        var names: [String] = []
        for dev in singleModeDevices {
            guard let fp = MacLanCoordinator.fingerprint(for: dev.name) else {
                names.append(dev.name)
                continue
            }
            if ambiguous.contains(fp) {
                names.append(dev.name)
            }
        }
        return names
    }

    func startLanPairingHost() {
        if !lanConflictDetectionEnabled { lanConflictDetectionEnabled = true }
        if !lanSignalRelayEnabled { lanSignalRelayEnabled = true }
        lanPairingFeedbackText = nil
        lanPairingFeedbackIsError = false
        _ = lanCoordinator.startHostingPairingCode()
    }

    func cancelLanPairingHost() {
        lanCoordinator.cancelHostingPairingCode()
    }

    func submitLanPairingCode(peerId: String, code: String, onSuccess: @escaping () -> Void = {}) {
        lanPairingFeedbackText = nil
        lanPairingFeedbackIsError = false
        lanPairingBusy = true
        lanCoordinator.pairWithPeer(peerId: peerId, code: code) { [weak self] result in
            guard let self else { return }
            self.lanPairingBusy = false
            switch result {
            case .success(let hostName):
                self.lanPairingFeedbackIsError = false
                self.lanPairingFeedbackText = self.appLanguage.f("settings.lan_pair_success", hostName)
                onSuccess()
            case .failure(let err):
                self.lanPairingFeedbackIsError = true
                switch err {
                case .invalidCode:
                    self.lanPairingFeedbackText = self.appLanguage.s("settings.lan_pair_err_invalid_code")
                case .notHosting:
                    self.lanPairingFeedbackText = self.appLanguage.s("settings.lan_pair_err_not_hosting")
                case .peerNotFound, .connectionFailed:
                    self.lanPairingFeedbackText = self.appLanguage.s("settings.lan_pair_err_unreachable")
                case .cancelled:
                    self.lanPairingFeedbackText = nil
                    self.lanPairingFeedbackIsError = false
                }
            }
        }
    }

    func unpairLanPeer(peerId: String) {
        lanCoordinator.unpairPeer(peerId: peerId)
    }

    /// 检测本机是否绑定了多台同名（指纹碰撞）设备；存在重复指纹时跳过该指纹的局域网共享以防本机内部串线
    func ambiguousLocalFingerprints() -> Set<String> {
        var counts: [String: Int] = [:]
        for dev in singleModeDevices {
            guard let fp = MacLanCoordinator.fingerprint(for: dev.name) else { continue }
            counts[fp, default: 0] += 1
        }
        return Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
    }

    func syncLanCoordinatorKeys(now: Date = Date()) {
        let ambiguousFPs = ambiguousLocalFingerprints()
        var descriptors: [MacLanCoordinator.LocalKeyDescriptor] = []
        var activeFPs: Set<String> = []
        for dev in singleModeDevices {
            guard let fp = MacLanCoordinator.fingerprint(for: dev.name),
                  !ambiguousFPs.contains(fp) else { continue }
            descriptors.append(.init(id: dev.id, name: dev.name, fingerprint: fp))
            // 首次宣称持主必须真正处于 `.connected` 杜绝单包虚报；
            // 已处于持主态时保留 6s 例行重连宽限，避免 iOS 66s 断链 0.6s 重连空隙立刻发 send_lost 喊醒对端迎头撞车
            let localAge = singleKeyStates[dev.id]?.localLastSeenAt.map { now.timeIntervalSince($0) }
            let isYielded = lanYieldedUntil[dev.id].map { $0 > now } ?? false
            if MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
                isTargetConnected: singleScanner.isTargetConnected(dev.id),
                isLanYielded: isYielded,
                wasPreviouslyActive: lastPublishedActiveLocalFPs.contains(fp),
                secondsSinceLocalSeen: localAge
            ) {
                activeFPs.insert(fp)
            }
        }
        let droppedFPs = lastPublishedActiveLocalFPs.subtracting(activeFPs)
        for fp in droppedFPs {
            lanCoordinator.publishLocalKeyLost(fingerprint: fp)
        }
        lastPublishedActiveLocalFPs = activeFPs
        lanCoordinator.updateLocalKeys(descriptors, activeLocalFingerprints: activeFPs)
    }

    func handleLanRelayedRSSI(fingerprint: String, rssi: Int, peerHostName: String, peerId: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
        guard !ambiguousLocalFingerprints().contains(fingerprint) else { return }
        let now = Date()
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        var yieldChanged = false

        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
            let hasFreshLocalBLE = state.localLastSeenAt.map { now.timeIntervalSince($0) < 4.0 } ?? false
            let localRSSI = hasFreshLocalBLE ? (state.filteredRSSI ?? state.rawRSSI) : nil
            let localEffectiveRSSI: Int? = hasFreshLocalBLE ? {
                if let f = state.filteredRSSI, let r = state.rawRSSI { return max(f, r) }
                return state.rawRSSI ?? state.filteredRSSI
            }() : nil

            // 锁屏临门冲刺保护：若本机已有新鲜本地蓝牙且已命中 hit1 待确认，或实测信号已进入解锁冲刺区（>= target - 4 dB 且对端未贴脸），
            // 绝不因对端 LAN 转发而 yield_enter 自断蓝牙（避免白等 5.5~7s），等本机 0.5s 解开桌面后再走亮屏主从让渡
            let sprintTargetRSSI = proximityPolicy.effectiveApproachUnlockThreshold(
                hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
                suppressedBorderline: suppressBorderlineApproachInCurrentLock
            )
            if MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
                isScreenLocked: lockedNow,
                isApproachArmed: isApproachUnlockActive && state.isApproachArmed,
                hasFreshLocalBLE: hasFreshLocalBLE,
                localEffectiveRSSI: localEffectiveRSSI,
                peerRSSI: rssi,
                targetRSSI: sprintTargetRSSI,
                consecutiveApproachHits: state.consecutiveApproachHits
            ) {
                DebugTrace.shared.logThrottled(
                    key: "lan.sprint_protect.\(dev.id)",
                    minInterval: 2.0,
                    category: "LAN",
                    "protect_approach_sprint id=\(DebugTrace.shortId(dev.id)) localEff=\(localEffectiveRSSI.map(String.init) ?? "nil") target=\(Int(sprintTargetRSSI)) hits=\(state.consecutiveApproachHits) peer=\(peerHostName)(\(rssi))"
                )
                continue
            }

            // 若本机本地蓝牙已断流，或双方同时连上但对端明显更近（>= +4 dB）或仲裁由对端持主，则采用对端信号
            if hasFreshLocalBLE && !lanCoordinator.shouldYieldBLE(localRSSI: localRSSI, peerRSSI: rssi, toPeerId: peerId) {
                DebugTrace.shared.logThrottled(
                    key: "lan.keep_local.\(dev.id)",
                    minInterval: 5.0,
                    category: "LAN",
                    "keep_local id=\(DebugTrace.shortId(dev.id)) local=\(localRSSI.map(String.init) ?? "nil") peer=\(peerHostName)(\(rssi))"
                )
                continue
            }

            let keepLocalOpenForProbe = MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
                isScreenLocked: lockedNow,
                isApproachArmed: isApproachUnlockActive && state.isApproachArmed,
                hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
                peerRSSI: rssi,
                lastProbePeerRSSI: state.lastLanProbePeerRSSI,
                probeWindowStart: state.lockedLanProbeWindowStart,
                lastProbeRequestedAt: state.lastLanProbeRequestedAt,
                now: now
            )

            if keepLocalOpenForProbe {
                if state.lockedLanProbeWindowStart == nil {
                    state.lockedLanProbeWindowStart = now
                    DebugTrace.shared.logThrottled(
                        key: "lan.probe_open.\(dev.id)",
                        minInterval: 5.0,
                        category: "LAN",
                        "probe_window_open id=\(DebugTrace.shortId(dev.id)) peer=\(peerHostName) peerRSSI=\(rssi) lastProbePeer=\(state.lastLanProbePeerRSSI.map(String.init) ?? "nil")"
                    )
                }
                // 保持本机 BLE 开放以便自测真实距离（若此前在让渡态，立刻解除并唤起本地蓝牙）
                if lanYieldedUntil.removeValue(forKey: dev.id) != nil {
                    yieldChanged = true
                }
                // 试连 2 秒仍无本地信号（典型为 iPhone 息屏单链路被对端占着），礼貌发 probe 请对端松手 3.5 秒
                if MacLanCoordinator.LanProbePolicy.shouldSendProbeRequest(
                    probeWindowStart: state.lockedLanProbeWindowStart,
                    lastProbeRequestedAt: state.lastLanProbeRequestedAt,
                    hasFreshLocalBLE: hasFreshLocalBLE,
                    now: now
                ) {
                    state.lastLanProbeRequestedAt = now
                    state.lastLanProbePeerRSSI = rssi
                    DebugTrace.shared.log("LAN", "probe_sent id=\(DebugTrace.shortId(dev.id)) peer=\(peerHostName) peerRSSI=\(rssi)")
                    lanCoordinator.requestPeerBLEProbe(fingerprint: fingerprint, toPeerId: peerId)
                }
                singleKeyStates[dev.id] = state
            } else {
                // 探距窗口刚结束仍未连上，或对端本就贴脸/刚完成仲裁让渡：记录当前对端信号并安静让渡，绝不抢蓝牙
                if state.lockedLanProbeWindowStart != nil {
                    DebugTrace.shared.log("LAN", "probe_window_end_yield id=\(DebugTrace.shortId(dev.id)) peer=\(peerHostName) peerRSSI=\(rssi)")
                    state.lockedLanProbeWindowStart = nil
                    state.lastLanProbePeerRSSI = rssi
                    singleKeyStates[dev.id] = state
                } else if lockedNow && hasFreshLocalBLE && rssi < MacLanCoordinator.LanProbePolicy.peerCloseEnoughRSSI {
                    // 刚自测完本机且经 shouldYieldBLE 确认对端更近：记住此刻对端 RSSI，避免原地反复重探
                    state.lastLanProbePeerRSSI = rssi
                    singleKeyStates[dev.id] = state
                } else if rssi >= MacLanCoordinator.LanProbePolicy.peerCloseEnoughRSSI {
                    state.lockedLanProbeWindowStart = nil
                    state.lastLanProbePeerRSSI = rssi
                    singleKeyStates[dev.id] = state
                }
                if lanYieldedUntil[dev.id] == nil {
                    yieldChanged = true
                    DebugTrace.shared.log("LAN", "yield_enter id=\(DebugTrace.shortId(dev.id)) peer=\(peerHostName) peerRSSI=\(rssi) locked=\(lockedNow)")
                }
                lanYieldedUntil[dev.id] = now.addingTimeInterval(5.5)
            }

            lastLanRelayAcceptedAt = now
            if activeLanRelayPeerName != peerHostName {
                activeLanRelayPeerName = peerHostName
            }
            // 锁屏态若本机已有新鲜本地蓝牙信号且正保持开放测距或有待确认走近命中（hit1），
            // 绝不用对端 LAN 信号污染本机平滑器或清零 consecutiveApproachHits
            if MacLanCoordinator.LanProbePolicy.shouldFeedRelayedSignalIntoLocalState(
                isScreenLocked: lockedNow,
                hasFreshLocalBLE: hasFreshLocalBLE,
                keepLocalOpenForProbe: keepLocalOpenForProbe,
                hasPendingApproachHit: state.consecutiveApproachHits > 0
            ) {
                handleSingleModeSignal(deviceId: dev.id, rawRSSI: rssi, isLanRelay: true)
            } else {
                DebugTrace.shared.logThrottled(
                    key: "lan.skip_feed.\(dev.id)",
                    minInterval: 3.0,
                    category: "LAN",
                    "skip_feed_local_fresh id=\(DebugTrace.shortId(dev.id)) local=\(localRSSI.map(String.init) ?? "nil") peer=\(peerHostName)(\(rssi)) hits=\(state.consecutiveApproachHits)"
                )
            }
        }
        if yieldChanged {
            refreshLanYieldedTargets(now: now)
        }
    }

    func handleLanRelayedLost(fingerprint: String, peerHostName: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
        guard !ambiguousLocalFingerprints().contains(fingerprint) else { return }
        let now = Date()
        var resumedIds: [UUID] = []
        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            if lanYieldedUntil.removeValue(forKey: dev.id) != nil {
                resumedIds.append(dev.id)
            }
            // 绝不把对端失联（如 MacBook 合盖休眠/蓝牙短暂抖动）直接记为本机 linkLostAt 导致 5 秒误锁：
            // 改为立即解除蓝牙让渡并唤醒本机真实 BLE 接管；若手机确已离桌，本机常规静默超时会自然锁屏。
        }
        if !resumedIds.isEmpty {
            DebugTrace.shared.log("LAN", "peer_lost peer=\(peerHostName) resumed=[\(resumedIds.map(DebugTrace.shortId).joined(separator: ","))]")
            lastLanHandoverTransitionAt = now
            // refreshLanYieldedTargets 内部已对刚解除让渡的钥匙立即发起建连与扫描，不再重复强制取消
            refreshLanYieldedTargets(now: now)
        }
        if activeLanRelayPeerName == peerHostName {
            activeLanRelayPeerName = nil
        }
    }

    /// 收到同局域网主机「弱信号让贤」信号：立即解除本机让渡并抢连测距，若手机确实挪到了本机附近则自动升格为新主机
    func handleLanPeerYieldedBLE(fingerprint: String, peerHostName: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
        let now = Date()
        lastLanHandoverTransitionAt = now
        var resumedIds: Set<UUID> = []
        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            if lanYieldedUntil.removeValue(forKey: dev.id) != nil {
                resumedIds.insert(dev.id)
            }
        }
        if !resumedIds.isEmpty {
            refreshLanYieldedTargets(now: now)
        }
        DebugTrace.shared.log("LAN", "peer_yielded_rx peer=\(peerHostName) resumed=[\(resumedIds.map(DebugTrace.shortId).joined(separator: ","))]")
        // 仅对原本未处于让渡态（未由 refreshLanYieldedTargets 刚建连）的钥匙刷新旧挂起，避免 0.0s 自杀刚建好的新连接
        for dev in singleModeDevices where MacLanCoordinator.fingerprint(for: dev.name) == fingerprint && !resumedIds.contains(dev.id) {
            singleScanner.recoverTarget(id: dev.id, forceReconnect: false, interruptConnecting: true)
        }
    }

    /// 收到锁屏对端的礼貌探距请求（`probe`）：
    /// 若本机当前不处于贴脸态（< -48 dBm）且用户未正在敲键鼠，则礼貌松手 3.5 秒并广播 `yield` 让锁屏端立刻测距，
    /// 3.5 秒远低于亮屏 15~20s 静默锁屏线，绝不会导致本机误锁。
    func handleLanPeerRequestedBLEProbe(fingerprint: String, peerHostName: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
        let now = Date()
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        let activelyUsing = !lockedNow && screenMonitor.currentHardwareIdleSeconds < 3.0
        var yieldChanged = false

        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
            let hasFreshLocal = state.localLastSeenAt.map { now.timeIntervalSince($0) < 6.0 } ?? false
            guard hasFreshLocal else { continue }
            let localRSSI = state.filteredRSSI ?? state.rawRSSI
            let isHoldingActiveBLE = singleScanner.isTargetConnected(dev.id)

            let accepted = MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
                localRSSI: localRSSI,
                isHoldingActiveBLE: isHoldingActiveBLE,
                isUserActivelyTypingOrMoving: activelyUsing,
                lastHandoverAt: state.lastLanHandoverAt,
                now: now
            )
            DebugTrace.shared.log(
                "LAN",
                "probe_rx id=\(DebugTrace.shortId(dev.id)) peer=\(peerHostName) localRSSI=\(localRSSI.map(String.init) ?? "nil") connected=\(isHoldingActiveBLE) activelyUsing=\(activelyUsing) accepted=\(accepted)"
            )
            guard accepted else { continue }

            state.lastLanHandoverAt = now
            state.weakForLanHandoverSince = nil
            singleKeyStates[dev.id] = state
            lastLanHandoverTransitionAt = now
            lanYieldedUntil[dev.id] = now.addingTimeInterval(MacLanCoordinator.LanProbePolicy.politeYieldDurationSeconds)
            yieldChanged = true
            lanCoordinator.publishLocalKeyYield(fingerprint: fingerprint)
        }
        if yieldChanged {
            refreshLanYieldedTargets(now: now)
        }
    }

    /// 锁屏且钥匙处于局域网让渡态时，被动扫描收到本机近场广播的处理入口：
    /// 弱包直接忽略（绝不触发 cm.connect 或干扰对端）；仅在强近场（>= targetRSSI + 4 dB）或 2.5 秒内连收两包达标时，
    /// 解除让渡并转入标准本机 BLE 测距与解锁管线，彻底解决「手机就在本机旁却因让渡死锁无法解锁」问题。
    func handleYieldedPassiveSignal(deviceId: UUID, rawRSSI: Int) {
        let now = Date()
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        guard lockedNow,
              isApproachUnlockActive,
              hasActivePairedDevice,
              hasPassword,
              !isInActiveQuietHours,
              !screenMonitor.isManualLockStrictlyBlocked,
              screenMonitor.remainingCooldownSeconds <= 0,
              var state = singleKeyStates[deviceId],
              state.isApproachArmed else {
            return
        }

        let targetRSSI = proximityPolicy.effectiveApproachUnlockThreshold(
            hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
            suppressedBorderline: suppressBorderlineApproachInCurrentLock
        )
        guard Double(rawRSSI) >= targetRSSI else {
            DebugTrace.shared.logThrottled(
                key: "lan.passive_low.\(deviceId)",
                minInterval: 3.0,
                category: "LAN",
                "passive_ear_below id=\(DebugTrace.shortId(deviceId)) rssi=\(rawRSSI) target=\(Int(targetRSSI))"
            )
            if state.lastYieldedPassiveHitAt != nil {
                state.lastYieldedPassiveHitAt = nil
                singleKeyStates[deviceId] = state
            }
            return
        }

        let isStrongInstant = Double(rawRSSI) >= targetRSSI + 4.0
        let isSecondHitWithinWindow = state.lastYieldedPassiveHitAt.map {
            now.timeIntervalSince($0) <= 2.5
        } ?? false

        guard isStrongInstant || isSecondHitWithinWindow else {
            DebugTrace.shared.log(
                "LAN",
                "passive_ear_hit1 id=\(DebugTrace.shortId(deviceId)) rssi=\(rawRSSI) target=\(Int(targetRSSI)) waiting_confirm"
            )
            state.lastYieldedPassiveHitAt = now
            singleKeyStates[deviceId] = state
            return
        }

        DebugTrace.shared.log(
            "LAN",
            "passive_ear_takeover id=\(DebugTrace.shortId(deviceId)) rssi=\(rawRSSI) target=\(Int(targetRSSI)) instant=\(isStrongInstant)"
        )
        state.lastYieldedPassiveHitAt = nil
        state.lastLanProbePeerRSSI = nil
        singleKeyStates[deviceId] = state
        lanYieldedUntil.removeValue(forKey: deviceId)
        refreshLanYieldedTargets(now: now)
        handleSingleModeSignal(deviceId: deviceId, rawRSSI: rawRSSI, isLanRelay: false)
    }

    func refreshLanYieldedTargets(now: Date = Date()) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else {
            lanYieldedUntil.removeAll()
            singleScanner.setLanYieldedTargets([])
            return
        }
        let previousCount = lanYieldedUntil.count
        let active = lanYieldedUntil.filter { $0.value > now }
        let expiredCount = previousCount - active.count
        lanYieldedUntil = active
        if expiredCount > 0 {
            lastLanHandoverTransitionAt = now
            DebugTrace.shared.log("LAN", "handover_grace_yield_expired count=\(expiredCount)")
        }
        singleScanner.setLanYieldedTargets(Set(active.keys))
    }
}
