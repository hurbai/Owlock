import Foundation
import CoreBluetooth
import IOBluetooth

/// BLE 扫描与多钥匙主动测距器（支持多设备同时建连 readRSSI，失败自动回退被动扫描）
@MainActor
final class SingleModeBLEScanner: NSObject {
    var onDevicesUpdated: (([SingleModeDevice]) -> Void)?
    var onTargetSignal: ((UUID, Int) -> Void)?
    /// 锁屏且钥匙处于局域网让渡态时，被动扫描捕获到的近场广播回调（绝不触发 cm.connect，由上层确认近场后再接管）
    var onYieldedPassiveSignal: ((UUID, Int) -> Void)?
    /// 主动连接因「链路超时」断开（设备真的走出范围，而非 iOS 每 68 秒的常规空闲回收）时触发
    var onLinkLost: ((UUID) -> Void)?

    private(set) var targetDeviceIds: Set<UUID> = []
    /// 已由同局域网其他 Mac 接管蓝牙连接并通过局域网实时共享信号的钥匙 ID（本机暂停对其 cm.connect，彻底杜绝双 Mac 互抢蓝牙导致双双掉线）
    private(set) var lanYieldedTargetIds: Set<UUID> = []
    private var allowPassiveScanWhileYielded: Bool = false
    private(set) var isDiscoveringNewDevices: Bool = false
    private(set) var filterPhonesAndWatchesOnly: Bool = true

    private var centralManager: CBCentralManager?
    private var pruneTimer: Timer?
    private var rssiPollTimer: Timer?
    private var reconnectTimers: [UUID: Timer] = [:]
    private var connectTimeoutTimers: [UUID: Timer] = [:]
    private var connectingSince: [UUID: Date] = [:]
    private var consecutiveConnectTimeouts: [UUID: Int] = [:]
    private var lastScanRestartAt: Date = .distantPast
    private var rssiPollInterval: TimeInterval = 1.5
    private var isActive = false
    private var discoveredMap: [UUID: (device: SingleModeDevice, isPhoneOrWatch: Bool, lastSeen: Date)] = [:]
    private var peripheralCache: [UUID: CBPeripheral] = [:]
    private var activePeripherals: [UUID: CBPeripheral] = [:]
    /// 记录由本机主动调用 `cancelPeripheralConnection` 触发撤单的设备 ID，防止 1ms 后回调的 `didDisconnect` 覆盖极短重挂定时器
    private var intentionalCancelIds: Set<UUID> = []
    private var lastListEmitAt: Date = .distantPast
    /// 局域网 Bonjour 发现的其他 Mac 主机名（小写）与系统蓝牙缓存中标记为 Computer (Major Class 0x01) 的电脑名，用于从「只看手机/手表」列表中自动排除自定义命名的 Mac
    private var excludedLanMacNames: Set<String> = []
    private var cachedBluetoothComputerNames: Set<String> = []
    private var lastComputerCacheRefreshAt: Date = .distantPast
    /// 扫描/添加设备期间，对附近 Apple 设备按需发一次 0.3s 极短 GATT 0x180A/0x2A24 型号探测并立刻断开，精确区分自定义命名的 MacBook/iMac/iPad/Watch/iPhone
    private static let deviceInfoServiceUUID = CBUUID(string: "180A")
    private static let modelNumberCharUUID = CBUUID(string: "2A24")
    private var probedModels: [UUID: String] = [:]
    private var probeAttemptedIds: Set<UUID> = []
    private var probingPeripherals: [UUID: CBPeripheral] = [:]
    private var probeTimeoutTimers: [UUID: Timer] = [:]

    deinit {
        pruneTimer?.invalidate()
        rssiPollTimer?.invalidate()
        for timer in reconnectTimers.values {
            timer.invalidate()
        }
        for timer in connectTimeoutTimers.values {
            timer.invalidate()
        }
        for timer in probeTimeoutTimers.values {
            timer.invalidate()
        }
    }

    func setTargets(_ ids: Set<UUID>) {
        let removed = targetDeviceIds.subtracting(ids)
        targetDeviceIds = ids
        lanYieldedTargetIds.formIntersection(ids)

        for id in removed {
            disconnectPeripheral(id: id)
            peripheralCache.removeValue(forKey: id)
        }
        for id in ids {
            discoveredMap.removeValue(forKey: id)
        }

        if isActive {
            if ids.isEmpty || isDiscoveringNewDevices {
                beginScan()
            }
            for id in ids {
                connectToTargetIfPossible(id: id)
            }
            syncScanState()
        }
        emitSortedDevices(force: true)
    }

    /// 添加第 2/3 把备用钥匙时临时开启附近设备扫描（不影响已有钥匙的主动连接）
    func setDiscoveringNewDevices(_ enabled: Bool) {
        guard isDiscoveringNewDevices != enabled else { return }
        isDiscoveringNewDevices = enabled
        if enabled {
            // 重新开始扫描时仅保留已成功读到型号的记录，允许此前偶发超时的设备再次补探
            probeAttemptedIds.formIntersection(Set(probedModels.keys))
        } else {
            cancelAllModelProbes()
            discoveredMap.removeAll()
            onDevicesUpdated?([])
        }
        if isActive {
            if enabled {
                beginScan()
                emitSortedDevices(force: true)
            } else {
                syncScanState()
            }
        }
    }

    func start() {
        isActive = true
        if centralManager == nil {
            centralManager = CBCentralManager(delegate: self, queue: .main)
        } else if centralManager?.state == .poweredOn {
            if targetDeviceIds.isEmpty || isDiscoveringNewDevices {
                beginScan()
            }
            for id in targetDeviceIds {
                connectToTargetIfPossible(id: id)
            }
            syncScanState()
        }
        startPruneTimer()
    }

    func stop() {
        isActive = false
        isDiscoveringNewDevices = false
        pruneTimer?.invalidate()
        pruneTimer = nil
        cancelAllModelProbes()
        disconnectAllPeripherals()
        centralManager?.stopScan()
        discoveredMap.removeAll()
        peripheralCache.removeAll()
        onDevicesUpdated?([])
    }

    func clearDiscovered() {
        probeAttemptedIds.formIntersection(Set(probedModels.keys))
        discoveredMap.removeAll()
        onDevicesUpdated?([])
    }

    func setFilterPhonesAndWatchesOnly(_ enabled: Bool) {
        guard filterPhonesAndWatchesOnly != enabled else { return }
        filterPhonesAndWatchesOnly = enabled
        emitSortedDevices(force: true)
    }

    func setExcludedLanMacNames(_ names: Set<String>) {
        guard excludedLanMacNames != names else { return }
        excludedLanMacNames = names
        emitSortedDevices(force: true)
    }

    /// 设置由局域网对端代持蓝牙连接的钥匙集合：让渡中的钥匙主动断开并暂停本地 cm.connect，对端失联时瞬间恢复本地接管
    func setLanYieldedTargets(_ ids: Set<UUID>) {
        let valid = ids.intersection(targetDeviceIds)
        guard lanYieldedTargetIds != valid else { return }
        let newlyYielded = valid.subtracting(lanYieldedTargetIds)
        let resumed = lanYieldedTargetIds.subtracting(valid)
        lanYieldedTargetIds = valid
        DebugTrace.shared.log(
            "BLE",
            "lan_yield_set yielded=[\(newlyYielded.map(DebugTrace.shortId).joined(separator: ","))] resumed=[\(resumed.map(DebugTrace.shortId).joined(separator: ","))] activeYielded=\(valid.count)"
        )

        for id in newlyYielded {
            disconnectPeripheral(id: id)
        }
        if isActive {
            for id in resumed {
                connectToTargetIfPossible(id: id)
            }
            syncScanState()
        }
    }

    /// 锁屏待走近唤醒期间允许在局域网让渡态下保持纯被动扫描（零 cm.connect 争抢）；亮屏桌面自动关闭以节省射频与 CPU
    func setAllowPassiveScanWhileYielded(_ enabled: Bool) {
        guard allowPassiveScanWhileYielded != enabled else { return }
        allowPassiveScanWhileYielded = enabled
        DebugTrace.shared.log("BLE", "allow_passive_while_yielded=\(enabled)")
        syncScanState()
    }

    private func refreshBluetoothComputerNamesIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastComputerCacheRefreshAt) >= 30.0 else { return }
        lastComputerCacheRefreshAt = now

        var names: Set<String> = []
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let recent = (IOBluetoothDevice.recentDevices(32) as? [IOBluetoothDevice]) ?? []
        for dev in paired + recent {
            // Bluetooth CoD Major Device Class 0x01 = Computer (Desktop / Laptop / Server)
            if dev.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorComputer),
               let rawName = dev.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !rawName.isEmpty {
                names.insert(rawName)
            }
        }
        cachedBluetoothComputerNames = names
    }

    private func beginScan() {
        guard isActive, let cm = centralManager, cm.state == .poweredOn, !cm.isScanning else { return }
        DebugTrace.shared.log("BLE", "scan_start yielded=\(lanYieldedTargetIds.count) passiveAllowed=\(allowPassiveScanWhileYielded)")
        cm.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    /// 强制刷新 BLE 被动扫描窗口（解决多台 Mac 同时绑定同一台 iPhone 或蓝牙芯片偶发抖动时扫描静默/RPA 轮换漏包问题）
    private func restartScan(minInterval: TimeInterval = 3.0) {
        guard isActive, let cm = centralManager, cm.state == .poweredOn else { return }
        let now = Date()
        if cm.isScanning {
            guard now.timeIntervalSince(lastScanRestartAt) >= minInterval else { return }
            cm.stopScan()
        }
        lastScanRestartAt = now
        DebugTrace.shared.log("BLE", "scan_restart minInterval=\(String(format: "%.1f", minInterval))s")
        cm.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    /// 所有已绑定钥匙均已建立主动连接（或正由同局域网对端代持且无需锁屏近场被动监听）且未在添加新设备时，暂停泛扫描以节省蓝牙射频与 CPU
    private func syncScanState() {
        guard isActive, let cm = centralManager, cm.state == .poweredOn else { return }
        let allSatisfied = !targetDeviceIds.isEmpty && targetDeviceIds.allSatisfy {
            activePeripherals[$0]?.state == .connected
                || (lanYieldedTargetIds.contains($0) && !allowPassiveScanWhileYielded)
        }
        if allSatisfied && !isDiscoveringNewDevices {
            if cm.isScanning {
                DebugTrace.shared.log("BLE", "scan_stop allSatisfied=true")
                cm.stopScan()
            }
        } else {
            beginScan()
        }
    }

    /// 查询指定钥匙当前是否确实处于主动 GATT `.connected` 状态（区分真正持主连接与仅收到被动扫描广播）
    func isTargetConnected(_ id: UUID) -> Bool {
        activePeripherals[id]?.state == .connected
    }

    /// 持续挂起 `cm.connect` 的建连防卡死周期：
    /// - 前两次超时（刚断链或双机短时争抢）较快刷新（5s / 8s），撤单后仅 0.25~0.30s 立即重挂；
    /// - 确认离座（>= 2 次超时）后采用 12s 硬件级挂起 + 0.20s 极短重挂（>98.3% 在线监听占比），
    ///   兼顾零长盲区与防止 `bluetoothd` 长期发呆不响应新广播。
    nonisolated static func connectCycleTiming(forTimeoutCount previousTimeouts: Int) -> (pendingWindow: TimeInterval, rehangDelay: TimeInterval) {
        switch max(0, previousTimeouts) {
        case 0: return (5.0, 0.30)
        case 1: return (8.0, 0.25)
        default: return (12.0, 0.20)
        }
    }

    /// 判定 `recoverTarget` 是否应当取消当前仍在 `.connecting` 的挂起建连：
    /// - 常规 Watchdog 仅在真正超过当前周期上限 + 2s（超时器失灵卡死）时介入，绝不与 `connectTimeout` 互相打架；
    /// - 仅在收到对端 `peer_yielded_rx` 显式让贤（`interruptConnecting == true`）且已挂起 >= 4s 时才主动刷新抢连。
    nonisolated static func shouldCancelConnectingOnRecover(
        connectingAge: TimeInterval,
        pendingWindow: TimeInterval,
        interruptConnecting: Bool
    ) -> Bool {
        if interruptConnecting {
            return connectingAge >= 4.0
        }
        return connectingAge >= pendingWindow + 2.0
    }

    /// `didFailToConnect`（房间边缘加密握手失败）时的温和重试延迟：最高封顶 3.0s，避免出现 10s 盲区
    nonisolated static func failToConnectRetryDelay(forAttempts attempts: Int) -> TimeInterval {
        switch max(1, attempts) {
        case 1: return 1.0
        case 2: return 2.0
        default: return 3.0
        }
    }

    private func cancelIntentionalConnection(_ peripheral: CBPeripheral, id: UUID) {
        intentionalCancelIds.insert(id)
        peripheral.delegate = nil
        activePeripherals.removeValue(forKey: id)
        centralManager?.cancelPeripheralConnection(peripheral)
    }

    private func connectToTargetIfPossible(id: UUID) {
        guard isActive,
              !lanYieldedTargetIds.contains(id),
              let cm = centralManager,
              cm.state == .poweredOn else { return }
        let priorTimeouts = consecutiveConnectTimeouts[id] ?? 0
        let cycle = Self.connectCycleTiming(forTimeoutCount: priorTimeouts)
        if let existing = activePeripherals[id] {
            if existing.state == .connected {
                startRssiPolling(immediate: false)
                syncScanState()
                return
            }
            if existing.state == .connecting {
                // CoreBluetooth 的 connect() 永不超时；保留完整的硬件挂起窗口，仅在超过当前周期上限时撤单并交由极短重挂定时器重建
                let minCancelAge = max(4.5, cycle.pendingWindow - 0.5)
                if let since = connectingSince[id], Date().timeIntervalSince(since) < minCancelAge {
                    return
                }
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                DebugTrace.shared.log("BLE", "connect_cancel_stale id=\(DebugTrace.shortId(id)) priorTimeouts=\(priorTimeouts)")
                cancelIntentionalConnection(existing, id: id)
                scheduleReconnect(id: id, delay: cycle.rehangDelay)
                return
            }
        }

        let peripheral: CBPeripheral?
        if let cached = peripheralCache[id] {
            peripheral = cached
        } else {
            peripheral = cm.retrievePeripherals(withIdentifiers: [id]).first
        }

        guard let target = peripheral else {
            DebugTrace.shared.logThrottled(
                key: "ble.missing.\(id)",
                minInterval: 5.0,
                category: "BLE",
                "connect_missing_peripheral id=\(DebugTrace.shortId(id)) -> beginScan"
            )
            beginScan()
            return
        }
        intentionalCancelIds.remove(id)
        peripheralCache[id] = target
        activePeripherals[id] = target
        target.delegate = self
        connectingSince[id] = Date()
        DebugTrace.shared.log(
            "BLE",
            "connect_start id=\(DebugTrace.shortId(id)) pending=\(String(format: "%.1f", cycle.pendingWindow))s rehang=\(String(format: "%.2f", cycle.rehangDelay))s priorTimeouts=\(priorTimeouts)"
        )
        cm.connect(target, options: nil)
        scheduleConnectTimeout(id: id, timeout: cycle.pendingWindow)
    }

    /// 建连防卡死周期刷新：平时持续挂起硬件级 `cm.connect`（几乎零功耗且进门零空窗秒连），仅在周期到期后极短撤单重挂防状态机卡死
    private func scheduleConnectTimeout(id: UUID, timeout: TimeInterval = 5.0) {
        connectTimeoutTimers[id]?.invalidate()
        connectTimeoutTimers[id] = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.isActive,
                      self.targetDeviceIds.contains(id),
                      let cm = self.centralManager,
                      cm.state == .poweredOn else { return }
                self.connectTimeoutTimers.removeValue(forKey: id)
                guard let p = self.activePeripherals[id], p.state == .connecting else { return }

                let previousTimeouts = self.consecutiveConnectTimeouts[id] ?? 0
                let rehangDelay = Self.connectCycleTiming(forTimeoutCount: previousTimeouts).rehangDelay
                self.consecutiveConnectTimeouts[id] = previousTimeouts + 1
                DebugTrace.shared.log(
                    "BLE",
                    "connect_timeout id=\(DebugTrace.shortId(id)) count=\(previousTimeouts + 1) rehang=\(String(format: "%.2f", rehangDelay))s"
                )

                self.connectingSince.removeValue(forKey: id)
                self.cancelIntentionalConnection(p, id: id)
                if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
                    self.peripheralCache[id] = fresh
                }
                if !cm.isScanning {
                    self.beginScan()
                } else {
                    self.restartScan(minInterval: 30.0)
                }
                self.scheduleReconnect(id: id, delay: rehangDelay)
            }
        }
    }

    /// 主动恢复指定钥匙的蓝牙测距：解除假在线 `.connected` 或真正超时失灵的 `.connecting`；绝不无故打断正常挂起中的建连或正在接收广播的扫描
    func recoverTarget(id: UUID, forceReconnect: Bool = false, interruptConnecting: Bool = false) {
        guard isActive,
              let cm = centralManager,
              cm.state == .poweredOn,
              targetDeviceIds.contains(id),
              !lanYieldedTargetIds.contains(id) else { return }

        if let existing = activePeripherals[id] {
            switch existing.state {
            case .connected:
                if !forceReconnect {
                    DebugTrace.shared.log("BLE", "recover id=\(DebugTrace.shortId(id)) state=connected action=readRSSI")
                    existing.readRSSI()
                    if rssiPollTimer == nil {
                        startRssiPolling(immediate: false)
                    }
                    return
                }
                DebugTrace.shared.log("BLE", "recover id=\(DebugTrace.shortId(id)) state=connected action=force_reconnect")
                // 假在线（.connected 但长时间无 didReadRSSI 回调）：强制断开重连 + 刷新扫描
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                cancelIntentionalConnection(existing, id: id)
                if !activePeripherals.values.contains(where: { $0.state == .connected }) {
                    rssiPollTimer?.invalidate()
                    rssiPollTimer = nil
                }
                if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
                    peripheralCache[id] = fresh
                }
                restartScan(minInterval: 5.0)
                scheduleReconnect(id: id, delay: 0.30)
                return

            case .connecting:
                let priorTimeouts = consecutiveConnectTimeouts[id] ?? 0
                let pendingWindow = Self.connectCycleTiming(forTimeoutCount: priorTimeouts).pendingWindow
                let connectingAge = connectingSince[id].map { Date().timeIntervalSince($0) } ?? 999
                guard Self.shouldCancelConnectingOnRecover(
                    connectingAge: connectingAge,
                    pendingWindow: pendingWindow,
                    interruptConnecting: interruptConnecting
                ) else {
                    DebugTrace.shared.log(
                        "BLE",
                        "recover id=\(DebugTrace.shortId(id)) state=connecting action=keep_pending age=\(String(format: "%.1f", connectingAge))s window=\(String(format: "%.1f", pendingWindow))s"
                    )
                    if !cm.isScanning {
                        beginScan()
                    }
                    return
                }
                DebugTrace.shared.log(
                    "BLE",
                    "recover id=\(DebugTrace.shortId(id)) state=connecting action=cancel_rehang age=\(String(format: "%.1f", connectingAge))s interrupt=\(interruptConnecting)"
                )
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                cancelIntentionalConnection(existing, id: id)
                if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
                    peripheralCache[id] = fresh
                }
                if !cm.isScanning {
                    beginScan()
                }
                scheduleReconnect(id: id, delay: 0.20)
                return

            default:
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                activePeripherals.removeValue(forKey: id)
            }
        }

        DebugTrace.shared.log("BLE", "recover id=\(DebugTrace.shortId(id)) state=none action=connect_fresh force=\(forceReconnect)")
        if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
            peripheralCache[id] = fresh
        }
        if !cm.isScanning {
            beginScan()
        }
        connectToTargetIfPossible(id: id)
    }

    /// 锁屏且信号持续极弱时主动释放远距离 GATT 连接，给另一房间/桌边的其他 Mac 让出就近建连窗口（随后按较慢周期轻探，避免单机回桌失联）
    func releaseWeakConnectionForHandover(id: UUID, reconnectDelay: TimeInterval = 4.0) {
        guard isActive, targetDeviceIds.contains(id), !lanYieldedTargetIds.contains(id) else { return }
        DebugTrace.shared.log("BLE", "release_weak_handover id=\(DebugTrace.shortId(id)) reconnectDelay=\(String(format: "%.1f", reconnectDelay))s")
        disconnectPeripheral(id: id)
        beginScan()
        scheduleReconnect(id: id, delay: reconnectDelay)
    }

    private func disconnectPeripheral(id: UUID) {
        reconnectTimers[id]?.invalidate()
        reconnectTimers.removeValue(forKey: id)
        connectTimeoutTimers[id]?.invalidate()
        connectTimeoutTimers.removeValue(forKey: id)
        connectingSince.removeValue(forKey: id)
        consecutiveConnectTimeouts.removeValue(forKey: id)
        if let p = activePeripherals[id] {
            cancelIntentionalConnection(p, id: id)
        }
        if !activePeripherals.values.contains(where: { $0.state == .connected }) {
            rssiPollTimer?.invalidate()
            rssiPollTimer = nil
        }
    }

    private func disconnectAllPeripherals() {
        rssiPollTimer?.invalidate()
        rssiPollTimer = nil
        for timer in reconnectTimers.values {
            timer.invalidate()
        }
        reconnectTimers.removeAll()
        for timer in connectTimeoutTimers.values {
            timer.invalidate()
        }
        connectTimeoutTimers.removeAll()
        connectingSince.removeAll()
        consecutiveConnectTimeouts.removeAll()
        intentionalCancelIds.removeAll()
        for p in activePeripherals.values {
            p.delegate = nil
            centralManager?.cancelPeripheralConnection(p)
        }
        activePeripherals.removeAll()
    }

    /// 动态调整蓝牙主动 readRSSI 间隔（锁屏 1.0s，弹窗打开/校准 1.5s，亮屏后台降频至 3.0s）
    func setRssiPollInterval(_ interval: TimeInterval) {
        guard abs(rssiPollInterval - interval) > 0.05 else { return }
        let switchedToFaster = interval < rssiPollInterval
        rssiPollInterval = interval
        if isActive, activePeripherals.values.contains(where: { $0.state == .connected }) {
            // 切换到快档（如刚锁屏）时立刻补读一次，避免重建定时器后要再等一个完整周期
            startRssiPolling(immediate: switchedToFaster)
        }
    }

    /// 立即主动读取一次 RSSI（已连接外设立刻 `readRSSI()`；正在 `.connecting` 时仅确保扫描开启，绝不打断建连或重启扫描丢包）
    func readRSSINow(for id: UUID? = nil) {
        guard isActive else { return }
        let ids: [UUID] = id.map { [$0] } ?? Array(targetDeviceIds)
        for targetId in ids {
            if let p = activePeripherals[targetId], p.state == .connected {
                p.readRSSI()
            } else if lanYieldedTargetIds.contains(targetId) {
                continue
            } else if let p = activePeripherals[targetId], p.state == .connecting {
                beginScan()
            } else {
                beginScan()
                connectToTargetIfPossible(id: targetId)
            }
        }
    }

    /// 延迟指定秒数后补读一次 RSSI（仅对已建立主动连接的外设生效，未建连时保持被动扫描零打断以防丢包）
    func readRSSISoon(after delay: TimeInterval, for id: UUID? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                let ids: [UUID] = id.map { [$0] } ?? Array(self.targetDeviceIds)
                for targetId in ids {
                    if let p = self.activePeripherals[targetId], p.state == .connected {
                        p.readRSSI()
                    }
                }
            }
        }
    }

    private func startRssiPolling(immediate: Bool = true) {
        guard isActive else { return }
        let hasConnected = activePeripherals.values.contains(where: { $0.state == .connected })
        guard hasConnected else { return }
        syncScanState()
        if immediate {
            readRSSINow()
        }
        rssiPollTimer?.invalidate()
        rssiPollTimer = Timer.scheduledTimer(withTimeInterval: rssiPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                var anyNeedsScan = false
                for id in self.targetDeviceIds {
                    if let p = self.activePeripherals[id], p.state == .connected {
                        p.readRSSI()
                    } else if self.lanYieldedTargetIds.contains(id) {
                        if self.allowPassiveScanWhileYielded {
                            anyNeedsScan = true
                        }
                    } else {
                        anyNeedsScan = true
                        self.connectToTargetIfPossible(id: id)
                    }
                }
                if anyNeedsScan {
                    self.beginScan()
                }
            }
        }
    }

    private func scheduleReconnect(id: UUID, delay: TimeInterval = 2.0) {
        reconnectTimers[id]?.invalidate()
        reconnectTimers[id] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.targetDeviceIds.contains(id) else { return }
                self.reconnectTimers.removeValue(forKey: id)
                self.connectToTargetIfPossible(id: id)
            }
        }
    }

    private func startPruneTimer() {
        pruneTimer?.invalidate()
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, (self.targetDeviceIds.isEmpty || self.isDiscoveringNewDevices) else { return }
                self.emitSortedDevices(force: true)
            }
        }
    }

    private func probeHardwareModelIfNeeded(peripheral: CBPeripheral, id: UUID, isApple: Bool, rssi: Int) {
        guard isActive,
              isApple,
              rssi >= -78,
              (targetDeviceIds.isEmpty || isDiscoveringNewDevices),
              !targetDeviceIds.contains(id),
              probedModels[id] == nil,
              !probeAttemptedIds.contains(id),
              probingPeripherals.count < 3,
              let cm = centralManager,
              cm.state == .poweredOn else { return }

        probeAttemptedIds.insert(id)
        probingPeripherals[id] = peripheral
        peripheral.delegate = self
        cm.connect(peripheral, options: nil)

        probeTimeoutTimers[id]?.invalidate()
        probeTimeoutTimers[id] = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.finishModelProbe(id: id)
            }
        }
    }

    private func finishModelProbe(id: UUID) {
        probeTimeoutTimers[id]?.invalidate()
        probeTimeoutTimers.removeValue(forKey: id)
        if let p = probingPeripherals.removeValue(forKey: id) {
            if !targetDeviceIds.contains(id) {
                p.delegate = nil
                centralManager?.cancelPeripheralConnection(p)
            }
        }
    }

    private func cancelAllModelProbes() {
        for id in Array(probingPeripherals.keys) {
            finishModelProbe(id: id)
        }
        for timer in probeTimeoutTimers.values {
            timer.invalidate()
        }
        probeTimeoutTimers.removeAll()
    }

    private func emitSortedDevices(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastListEmitAt) < 0.5 {
            return
        }
        lastListEmitAt = now
        refreshBluetoothComputerNamesIfNeeded()
        // 超过 5 秒未再收到广播即视为已关蓝牙/已离开，立刻从列表移除，并同步清理外设缓存防内存增长
        discoveredMap = discoveredMap.filter { key, value in
            !targetDeviceIds.contains(key) && now.timeIntervalSince(value.lastSeen) <= 5.0
        }
        peripheralCache = peripheralCache.filter { key, _ in
            targetDeviceIds.contains(key) || discoveredMap[key] != nil || probingPeripherals[key] != nil
        }
        let excludedComputers = excludedLanMacNames.union(cachedBluetoothComputerNames)
        let list = discoveredMap.values
            .map { entry -> (device: SingleModeDevice, isPhoneOrWatch: Bool) in
                var dev = entry.device
                let model = probedModels[dev.id] ?? dev.hardwareModel
                dev.hardwareModel = model

                var isPhoneOrWatch = entry.isPhoneOrWatch
                if let modelCategory = DeviceClassifier.classifyHardwareModel(model) {
                    switch modelCategory {
                    case .macComputer:
                        dev.isComputer = true
                        isPhoneOrWatch = false
                    case .phoneOrWatch:
                        dev.isComputer = false
                        isPhoneOrWatch = true
                    case .otherNonPhoneOrWatch:
                        isPhoneOrWatch = false
                    }
                }
                if DeviceClassifier.isKnownComputerHost(name: dev.name, knownHostNames: excludedComputers) {
                    dev.isComputer = true
                    isPhoneOrWatch = false
                } else if DeviceClassifier.isExcludedByName(dev.name) {
                    isPhoneOrWatch = false
                }
                return (dev, isPhoneOrWatch)
            }
            .filter { !filterPhonesAndWatchesOnly || $0.isPhoneOrWatch }
            .map { $0.device }
            .filter { $0.rssi > -82 && $0.rssi < 0 }
            .sorted { $0.rssi > $1.rssi }
        onDevicesUpdated?(Array(list.prefix(6)))
    }
}

extension SingleModeBLEScanner: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            DebugTrace.shared.log("BLE", "central_state=\(central.state.rawValue) active=\(self.isActive)")
            if central.state == .poweredOn && self.isActive {
                if self.targetDeviceIds.isEmpty || self.isDiscoveringNewDevices {
                    self.beginScan()
                }
                for id in self.targetDeviceIds {
                    self.connectToTargetIfPossible(id: id)
                }
                self.syncScanState()
            } else {
                self.rssiPollTimer?.invalidate()
                self.rssiPollTimer = nil
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard self.isActive else {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            if !self.targetDeviceIds.contains(id) {
                if self.probingPeripherals[id] != nil {
                    peripheral.delegate = self
                    peripheral.discoverServices([Self.deviceInfoServiceUUID])
                } else {
                    central.cancelPeripheralConnection(peripheral)
                }
                return
            }
            if self.lanYieldedTargetIds.contains(id) {
                DebugTrace.shared.log("BLE", "did_connect_cancelled_yielded id=\(DebugTrace.shortId(id))")
                self.connectTimeoutTimers[id]?.invalidate()
                self.connectTimeoutTimers.removeValue(forKey: id)
                self.reconnectTimers[id]?.invalidate()
                self.reconnectTimers.removeValue(forKey: id)
                self.connectingSince.removeValue(forKey: id)
                self.activePeripherals.removeValue(forKey: id)
                peripheral.delegate = nil
                central.cancelPeripheralConnection(peripheral)
                self.syncScanState()
                return
            }
            self.intentionalCancelIds.remove(id)
            let elapsedStr = self.connectingSince[id].map { String(format: "%.2fs", Date().timeIntervalSince($0)) } ?? "n/a"
            DebugTrace.shared.log("BLE", "did_connect id=\(DebugTrace.shortId(id)) elapsed=\(elapsedStr)")
            self.finishModelProbe(id: id)
            self.connectTimeoutTimers[id]?.invalidate()
            self.connectTimeoutTimers.removeValue(forKey: id)
            self.reconnectTimers[id]?.invalidate()
            self.reconnectTimers.removeValue(forKey: id)
            self.connectingSince.removeValue(forKey: id)
            self.consecutiveConnectTimeouts.removeValue(forKey: id)
            self.activePeripherals[id] = peripheral
            peripheral.delegate = self
            self.startRssiPolling(immediate: false)
            peripheral.readRSSI()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let errDesc = (error as NSError?).map { "\($0.domain):\($0.code)" } ?? "nil"
        MainActor.assumeIsolated {
            guard self.isActive else { return }
            if !self.targetDeviceIds.contains(id) {
                self.finishModelProbe(id: id)
                return
            }
            if self.activePeripherals[id] == nil && self.intentionalCancelIds.remove(id) != nil {
                return
            }
            self.connectTimeoutTimers[id]?.invalidate()
            self.connectTimeoutTimers.removeValue(forKey: id)
            self.connectingSince.removeValue(forKey: id)
            self.activePeripherals.removeValue(forKey: id)
            if !self.activePeripherals.values.contains(where: { $0.state == .connected }) {
                self.rssiPollTimer?.invalidate()
                self.rssiPollTimer = nil
            }
            if self.lanYieldedTargetIds.contains(id) {
                DebugTrace.shared.log("BLE", "did_fail_connect_yielded id=\(DebugTrace.shortId(id)) err=\(errDesc)")
                self.syncScanState()
                return
            }
            // 设备在房间边缘时握手加密超时属于常态：静默回退被动扫描不落盘，并按 1s → 2s → 3s 温和重连（不再留 10s 盲区）
            let attempts = (self.consecutiveConnectTimeouts[id] ?? 0) + 1
            self.consecutiveConnectTimeouts[id] = attempts
            let retryDelay = Self.failToConnectRetryDelay(forAttempts: attempts)
            DebugTrace.shared.log(
                "BLE",
                "did_fail_connect id=\(DebugTrace.shortId(id)) err=\(errDesc) attempts=\(attempts) retry=\(String(format: "%.1f", retryDelay))s"
            )
            self.beginScan()
            self.scheduleReconnect(id: id, delay: retryDelay)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let nsError = error as NSError?
        let errDesc = nsError.map { "\($0.domain):\($0.code)" } ?? "nil"
        let isLinkTimeout = (nsError?.domain == CBErrorDomain && nsError?.code == CBError.connectionTimeout.rawValue)
        MainActor.assumeIsolated {
            guard self.isActive else { return }
            if !self.targetDeviceIds.contains(id) {
                self.finishModelProbe(id: id)
                return
            }
            if self.activePeripherals[id] == nil && self.intentionalCancelIds.remove(id) != nil {
                DebugTrace.shared.log("BLE", "did_disconnect_intentional id=\(DebugTrace.shortId(id))")
                return
            }
            if let startedAt = self.connectingSince[id] {
                let sinceStart = Date().timeIntervalSince(startedAt)
                if sinceStart < 0.30 {
                    DebugTrace.shared.log(
                        "BLE",
                        "stale_disconnect_suspect id=\(DebugTrace.shortId(id)) sinceConnectStart=\(String(format: "%.3f", sinceStart))s err=\(errDesc)"
                    )
                }
            }
            self.connectTimeoutTimers[id]?.invalidate()
            self.connectTimeoutTimers.removeValue(forKey: id)
            self.connectingSince.removeValue(forKey: id)
            self.activePeripherals.removeValue(forKey: id)
            if !self.activePeripherals.values.contains(where: { $0.state == .connected }) {
                self.rssiPollTimer?.invalidate()
                self.rssiPollTimer = nil
            }
            if self.lanYieldedTargetIds.contains(id) {
                DebugTrace.shared.log("BLE", "did_disconnect_yielded id=\(DebugTrace.shortId(id)) err=\(errDesc)")
                self.syncScanState()
                return
            }
            // iOS 周期性主动断开属于正常省电行为，静默 0.6s 快速重连不落盘；
            // 仅在链路超时断开（设备确实远离）时保持 1.5s 重连并通知离桌检测
            let reconnectDelay: TimeInterval = isLinkTimeout ? 1.5 : 0.6
            DebugTrace.shared.log(
                "BLE",
                "did_disconnect id=\(DebugTrace.shortId(id)) err=\(errDesc) linkTimeout=\(isLinkTimeout) retry=\(String(format: "%.1f", reconnectDelay))s"
            )
            if isLinkTimeout {
                self.onLinkLost?(id)
            }
            self.beginScan()
            self.scheduleReconnect(id: id, delay: reconnectDelay)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssiVal = RSSI.intValue
        guard rssiVal < 0 && rssiVal > -120 else { return }

        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let periphName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitName = (localName?.isEmpty == false) ? localName : ((periphName?.isEmpty == false) ? periphName : nil)

        var isApple = false
        var appleType: UInt8? = nil
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           mfg.count >= 2, mfg[0] == 0x4C, mfg[1] == 0x00 {
            isApple = true
            if mfg.count >= 3 {
                appleType = mfg[2]
            }
        }

        // 过滤 Apple「查找网络」离线信标 (0x12)
        if isApple && appleType == 0x12 && explicitName == nil {
            return
        }

        let serviceUUIDStrings = ((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []).map { $0.uuidString }
        let id = peripheral.identifier

        MainActor.assumeIsolated {
            guard self.isActive else { return }

            if self.targetDeviceIds.contains(id) {
                if self.lanYieldedTargetIds.contains(id) {
                    if self.allowPassiveScanWhileYielded {
                        DebugTrace.shared.logThrottled(
                            key: "ble.passive.\(id)",
                            minInterval: 2.0,
                            category: "BLE",
                            "adv_yielded_passive id=\(DebugTrace.shortId(id)) rssi=\(rssiVal)"
                        )
                        self.peripheralCache[id] = peripheral
                        self.onYieldedPassiveSignal?(id, rssiVal)
                    }
                    return
                }
                self.peripheralCache[id] = peripheral
                self.onTargetSignal?(id, rssiVal)
                // 仅当设备信号较近 (>= -78 dBm) 时立刻清零退避并抢连；远端边缘弱信号遵守 1s→2s→3s 温和重连，避免反复加密握手失败
                let inBackoff = (self.consecutiveConnectTimeouts[id] ?? 0) > 0
                let curState = self.activePeripherals[id]?.state.rawValue ?? -1
                DebugTrace.shared.logThrottled(
                    key: "ble.adv.\(id)",
                    minInterval: 2.5,
                    category: "BLE",
                    "adv_target id=\(DebugTrace.shortId(id)) rssi=\(rssiVal) pState=\(curState) inBackoff=\(inBackoff)"
                )
                if rssiVal >= -78 {
                    self.consecutiveConnectTimeouts.removeValue(forKey: id)
                    self.reconnectTimers[id]?.invalidate()
                    self.reconnectTimers.removeValue(forKey: id)
                } else if self.reconnectTimers[id] != nil {
                    return
                }
                // 若尚未建立主动连接，趁此刻重新尝试建连以获得持续 readRSSI
                let state = self.activePeripherals[id]?.state
                if state != .connected && state != .connecting {
                    self.connectToTargetIfPossible(id: id)
                }
                return
            }

            // 仅显示有明确/系统已解析名称的设备，过滤无名随机 MAC 辅助广播（避免同一台手机出现分身或误绑会轮换的临时地址）
            guard (self.targetDeviceIds.isEmpty || self.isDiscoveringNewDevices), let name = explicitName else { return }
            let excludedComputers = self.excludedLanMacNames.union(self.cachedBluetoothComputerNames)
            let candidate = DeviceClassifier.isPhoneOrWatchCandidate(
                name: name,
                modelIdentifier: self.probedModels[id],
                isAppleDevice: isApple,
                knownLanMacHostNames: excludedComputers,
                appleContinuityType: appleType,
                serviceUUIDs: serviceUUIDStrings
            )
            self.peripheralCache[id] = peripheral
            let item = SingleModeDevice(id: id, name: name, rssi: rssiVal, isAppleDevice: isApple, hardwareModel: self.probedModels[id])
            let mergedCandidate = candidate || (self.discoveredMap[id]?.isPhoneOrWatch ?? false)
            self.discoveredMap[id] = (item, mergedCandidate, Date())
            self.probeHardwareModelIfNeeded(peripheral: peripheral, id: id, isApple: isApple, rssi: rssiVal)
            self.emitSortedDevices()
        }
    }
}

extension SingleModeBLEScanner: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let id = peripheral.identifier
        if let error {
            let nsErr = error as NSError
            DebugTrace.shared.logThrottled(
                key: "ble.read_err.\(id)",
                minInterval: 3.0,
                category: "BLE",
                "read_rssi_error id=\(DebugTrace.shortId(id)) err=\(nsErr.domain):\(nsErr.code)"
            )
            return
        }
        let rssiVal = RSSI.intValue
        guard rssiVal < 0 && rssiVal > -120 else { return }
        MainActor.assumeIsolated {
            guard self.isActive, self.targetDeviceIds.contains(id) else { return }
            self.onTargetSignal?(id, rssiVal)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.deviceInfoServiceUUID }) else {
                self.finishModelProbe(id: id)
                return
            }
            peripheral.discoverCharacteristics([Self.modelNumberCharUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard error == nil, let char = service.characteristics?.first(where: { $0.uuid == Self.modelNumberCharUUID }) else {
                self.finishModelProbe(id: id)
                return
            }
            peripheral.readValue(for: char)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        let model = (error == nil) ? characteristic.value.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        MainActor.assumeIsolated {
            if let model, !model.isEmpty {
                self.probedModels[id] = model
            }
            self.finishModelProbe(id: id)
            self.emitSortedDevices(force: true)
        }
    }
}
