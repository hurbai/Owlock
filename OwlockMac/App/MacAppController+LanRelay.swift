import Foundation

extension MacAppController {
    // MARK: - LAN Coordinator Wiring

    func bindLanCoordinatorCallbacks() {
        lanCoordinator.onConflictsChanged = { [weak self] conflicts in
            guard let self else { return }
            self.lanConflicts = conflicts
            if conflicts.isEmpty {
                self.dismissedLanConflictSignature = nil
                self.activeLanRelayPeerName = nil
                self.lanYieldedUntil.removeAll()
                self.singleScanner.setLanYieldedTargets([])
            }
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

    func syncLanCoordinatorKeys(now: Date = Date()) {
        var descriptors: [MacLanCoordinator.LocalKeyDescriptor] = []
        var activeFPs: Set<String> = []
        for dev in singleModeDevices {
            guard let fp = MacLanCoordinator.fingerprint(for: dev.name) else { continue }
            descriptors.append(.init(id: dev.id, name: dev.name, fingerprint: fp))
            if let localSeen = singleKeyStates[dev.id]?.localLastSeenAt,
               now.timeIntervalSince(localSeen) <= 12.0 {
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
        let now = Date()
        var yieldChanged = false
        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            let state = singleKeyStates[dev.id]
            let hasFreshLocalBLE = state?.localLastSeenAt.map { now.timeIntervalSince($0) < 4.0 } ?? false
            let localRSSI = hasFreshLocalBLE ? (state?.filteredRSSI ?? state?.rawRSSI) : nil
            // 若本机本地蓝牙已断流，或双方同时连上但对端明显更近（>= +4 dB）或仲裁由对端持主，则本机主动让渡并采用对端实时信号
            if hasFreshLocalBLE && !lanCoordinator.shouldYieldBLE(localRSSI: localRSSI, peerRSSI: rssi, toPeerId: peerId) {
                continue
            }
            if lanYieldedUntil[dev.id] == nil {
                yieldChanged = true
            }
            lanYieldedUntil[dev.id] = now.addingTimeInterval(5.5)
            lastLanRelayAcceptedAt = now
            if activeLanRelayPeerName != peerHostName {
                activeLanRelayPeerName = peerHostName
            }
            handleSingleModeSignal(deviceId: dev.id, rawRSSI: rssi, isLanRelay: true)
        }
        if yieldChanged {
            refreshLanYieldedTargets(now: now)
        }
    }

    func handleLanRelayedLost(fingerprint: String, peerHostName: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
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
            lastLanHandoverTransitionAt = now
            refreshLanYieldedTargets(now: now)
            for id in resumedIds {
                singleScanner.recoverTarget(id: id, forceReconnect: true)
            }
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
        var resumedIds: [UUID] = []
        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            if lanYieldedUntil.removeValue(forKey: dev.id) != nil {
                resumedIds.append(dev.id)
            }
        }
        if !resumedIds.isEmpty {
            refreshLanYieldedTargets(now: now)
        }
        for dev in singleModeDevices where MacLanCoordinator.fingerprint(for: dev.name) == fingerprint {
            singleScanner.recoverTarget(id: dev.id, forceReconnect: true)
        }
    }

    func refreshLanYieldedTargets(now: Date = Date()) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else {
            lanYieldedUntil.removeAll()
            singleScanner.setLanYieldedTargets([])
            return
        }
        lanYieldedUntil = lanYieldedUntil.filter { $0.value > now }
        singleScanner.setLanYieldedTargets(Set(lanYieldedUntil.keys))
    }
}
