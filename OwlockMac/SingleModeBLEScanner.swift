import Foundation
import CoreBluetooth
import IOBluetooth

struct SingleModeDevice: Identifiable, Equatable, Codable {
    let id: UUID
    var name: String
    var rssi: Int
    var isAppleDevice: Bool
    var isComputer: Bool? = nil
    /// 通过标准 BLE GATT 设备信息服务 (0x180A / 0x2A24) 读取到的硬件型号（如 "MacBookPro15,2"、"Watch5,2"、"iPhone16,1"）
    var hardwareModel: String? = nil
}

/// BLE 扫描与多钥匙主动测距器（支持多设备同时建连 readRSSI，失败自动回退被动扫描）
@MainActor
final class SingleModeBLEScanner: NSObject {
    var onDevicesUpdated: (([SingleModeDevice]) -> Void)?
    var onTargetSignal: ((UUID, Int) -> Void)?
    /// 主动连接因「链路超时」断开（设备真的走出范围，而非 iOS 每 68 秒的常规空闲回收）时触发
    var onLinkLost: ((UUID) -> Void)?

    private(set) var targetDeviceIds: Set<UUID> = []
    /// 已由同局域网其他 Mac 接管蓝牙连接并通过局域网实时共享信号的钥匙 ID（本机暂停对其 cm.connect，彻底杜绝双 Mac 互抢蓝牙导致双双掉线）
    private(set) var lanYieldedTargetIds: Set<UUID> = []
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
        cm.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    /// 所有已绑定钥匙均已建立主动连接（或正由同局域网对端代持共享）且未在添加新设备时，暂停泛扫描以节省蓝牙射频与 CPU
    private func syncScanState() {
        guard isActive, let cm = centralManager, cm.state == .poweredOn else { return }
        let allSatisfied = !targetDeviceIds.isEmpty && targetDeviceIds.allSatisfy {
            activePeripherals[$0]?.state == .connected || lanYieldedTargetIds.contains($0)
        }
        if allSatisfied && !isDiscoveringNewDevices {
            if cm.isScanning {
                cm.stopScan()
            }
        } else {
            beginScan()
        }
    }

    private func connectToTargetIfPossible(id: UUID) {
        guard isActive,
              !lanYieldedTargetIds.contains(id),
              let cm = centralManager,
              cm.state == .poweredOn else { return }
        if let existing = activePeripherals[id] {
            if existing.state == .connected {
                startRssiPolling(immediate: false)
                syncScanState()
                return
            }
            if existing.state == .connecting {
                // CoreBluetooth 的 connect() 永不超时；若在 .connecting 滞留超过 4.5 秒，说明被另一台 Mac 抢占或蓝牙卡住，主动取消并重建
                if let since = connectingSince[id], Date().timeIntervalSince(since) < 4.5 {
                    return
                }
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                existing.delegate = nil
                activePeripherals.removeValue(forKey: id)
                cm.cancelPeripheralConnection(existing)
            }
        }

        let peripheral: CBPeripheral?
        if let cached = peripheralCache[id] {
            peripheral = cached
        } else {
            peripheral = cm.retrievePeripherals(withIdentifiers: [id]).first
        }

        guard let target = peripheral else {
            beginScan()
            return
        }
        peripheralCache[id] = target
        activePeripherals[id] = target
        target.delegate = self
        connectingSince[id] = Date()
        cm.connect(target, options: nil)
        scheduleConnectTimeout(id: id)
    }

    /// 建连超时自愈：防止多台 Mac 同连一台 iPhone 或蓝牙抖动时永久卡死在 .connecting 导致“信号无”
    private func scheduleConnectTimeout(id: UUID, timeout: TimeInterval = 5.0) {
        connectTimeoutTimers[id]?.invalidate()
        connectTimeoutTimers[id] = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isActive,
                      self.targetDeviceIds.contains(id),
                      let cm = self.centralManager,
                      cm.state == .poweredOn else { return }
                self.connectTimeoutTimers.removeValue(forKey: id)
                guard let p = self.activePeripherals[id], p.state == .connecting else { return }

                let attempts = (self.consecutiveConnectTimeouts[id] ?? 0) + 1
                self.consecutiveConnectTimeouts[id] = attempts

                p.delegate = nil
                self.activePeripherals.removeValue(forKey: id)
                self.connectingSince.removeValue(forKey: id)
                cm.cancelPeripheralConnection(p)
                if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
                    self.peripheralCache[id] = fresh
                }
                self.restartScan(minInterval: 3.0)

                // 渐进退避：前两次快速重连抢回连接，设备真离开时降频至 10s 省电（一旦重新进入范围，didDiscover 会立刻瞬时重连）
                let retryDelay: TimeInterval
                switch attempts {
                case 1: retryDelay = 0.8
                case 2: retryDelay = 1.8
                case 3: retryDelay = 4.0
                default: retryDelay = 10.0
                }
                self.scheduleReconnect(id: id, delay: retryDelay)
            }
        }
    }

    /// 主动恢复指定钥匙的蓝牙测距：解除卡死的 .connecting 或假在线 .connected，并刷新被动扫描窗口
    func recoverTarget(id: UUID, forceReconnect: Bool = false) {
        guard isActive,
              let cm = centralManager,
              cm.state == .poweredOn,
              targetDeviceIds.contains(id),
              !lanYieldedTargetIds.contains(id) else { return }

        if let existing = activePeripherals[id] {
            switch existing.state {
            case .connected:
                if !forceReconnect {
                    existing.readRSSI()
                    if rssiPollTimer == nil {
                        startRssiPolling(immediate: false)
                    }
                    return
                }
                // 假在线（.connected 但长时间无 didReadRSSI 回调）：强制断开重连 + 刷新扫描
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                existing.delegate = nil
                activePeripherals.removeValue(forKey: id)
                cm.cancelPeripheralConnection(existing)
                if !activePeripherals.values.contains(where: { $0.state == .connected }) {
                    rssiPollTimer?.invalidate()
                    rssiPollTimer = nil
                }
                if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
                    peripheralCache[id] = fresh
                }
                restartScan(minInterval: 2.0)
                scheduleReconnect(id: id, delay: 0.4)
                return

            case .connecting:
                let stalled = connectingSince[id].map { Date().timeIntervalSince($0) >= 4.0 } ?? true
                guard forceReconnect || stalled else {
                    restartScan(minInterval: 3.0)
                    return
                }
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                existing.delegate = nil
                activePeripherals.removeValue(forKey: id)
                cm.cancelPeripheralConnection(existing)
                if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
                    peripheralCache[id] = fresh
                }
                restartScan(minInterval: 2.0)
                scheduleReconnect(id: id, delay: 0.4)
                return

            default:
                connectTimeoutTimers[id]?.invalidate()
                connectTimeoutTimers.removeValue(forKey: id)
                connectingSince.removeValue(forKey: id)
                activePeripherals.removeValue(forKey: id)
            }
        }

        if let fresh = cm.retrievePeripherals(withIdentifiers: [id]).first {
            peripheralCache[id] = fresh
        }
        restartScan(minInterval: 2.0)
        connectToTargetIfPossible(id: id)
    }

    /// 锁屏且信号持续极弱时主动释放远距离 GATT 连接，给另一房间/桌边的其他 Mac 让出就近建连窗口（随后按较慢周期轻探，避免单机回桌失联）
    func releaseWeakConnectionForHandover(id: UUID, reconnectDelay: TimeInterval = 4.0) {
        guard isActive, targetDeviceIds.contains(id), !lanYieldedTargetIds.contains(id) else { return }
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
        if let p = activePeripherals.removeValue(forKey: id) {
            p.delegate = nil
            centralManager?.cancelPeripheralConnection(p)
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

    /// 立即主动读取一次 RSSI（指定设备或全部已连接钥匙；若某钥匙未连上或卡在重连，则顺带唤醒扫描与重连）
    func readRSSINow(for id: UUID? = nil) {
        guard isActive else { return }
        let ids: [UUID] = id.map { [$0] } ?? Array(targetDeviceIds)
        for targetId in ids {
            if let p = activePeripherals[targetId], p.state == .connected {
                p.readRSSI()
            } else {
                recoverTarget(id: targetId, forceReconnect: false)
            }
        }
    }

    /// 延迟指定秒数后补读一次 RSSI（用于走近趋势快测或首次达标后的快速确认）
    func readRSSISoon(after delay: TimeInterval, for id: UUID? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor [weak self] in
                self?.readRSSINow(for: id)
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
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                var anyDisconnected = false
                for id in self.targetDeviceIds {
                    if let p = self.activePeripherals[id], p.state == .connected {
                        p.readRSSI()
                    } else {
                        anyDisconnected = true
                        self.connectToTargetIfPossible(id: id)
                    }
                }
                if anyDisconnected {
                    self.beginScan()
                }
            }
        }
    }

    private func scheduleReconnect(id: UUID, delay: TimeInterval = 2.0) {
        reconnectTimers[id]?.invalidate()
        reconnectTimers[id] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.targetDeviceIds.contains(id) else { return }
                self.reconnectTimers.removeValue(forKey: id)
                self.connectToTargetIfPossible(id: id)
            }
        }
    }

    private func startPruneTimer() {
        pruneTimer?.invalidate()
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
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
            Task { @MainActor [weak self] in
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
                let lowerName = dev.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let model = probedModels[dev.id] ?? dev.hardwareModel
                dev.hardwareModel = model

                var isPhoneOrWatch = entry.isPhoneOrWatch
                if let lowerModel = model?.lowercased() {
                    if lowerModel.hasPrefix("mac") {
                        dev.isComputer = true
                        isPhoneOrWatch = false
                    } else if lowerModel.hasPrefix("ipad") {
                        isPhoneOrWatch = false
                    } else if lowerModel.hasPrefix("iphone") || lowerModel.hasPrefix("watch") {
                        dev.isComputer = false
                        isPhoneOrWatch = true
                    }
                }
                if excludedComputers.contains(lowerName) {
                    dev.isComputer = true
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

    /// 优先按 BLE 协议特征（Apple Continuity 类型、HID 服务 UUID）再辅以名称识别手机与手表/手环，
    /// 即便用户把 iPhone 改名为 "Apple Tag" 等自定义名称，只要广播含 Apple Nearby Info (0x10) 仍能正常显示
    private nonisolated static func isPhoneOrWatchCandidate(
        name: String,
        isApple: Bool,
        appleType: UInt8?,
        serviceUUIDs: [CBUUID]
    ) -> Bool {
        // 1. 协议层硬排除：HID 键鼠/手柄 (0x1812)、AirPods/Beats 配对广播 (0x07)、AirPlay/HomePod (0x09)、FindMy (0x12)
        if serviceUUIDs.contains(where: { $0.uuidString.uppercased() == "1812" }) {
            return false
        }
        if isApple, let t = appleType, (t == 0x07 || t == 0x09 || t == 0x05 || t == 0x06 || t == 0x12) {
            return false
        }

        // 2. 明确的非手机/手表外设名称排除（不排除 "tag"，避免误伤改名手机）
        let lower = name.lowercased()
        let excludedKeywords = [
            "macbook", "imac", "mac mini", "mac studio", "mac pro", "ipad",
            "airpods", "homepod", "apple tv", "magic keyboard", "magic mouse", "magic trackpad",
            "mx master", "mx keys", "keychron", "hhkb", "filco", "logitech", "logi ", "razer",
            "sony wh", "sony wf", "bose ", "soundlink", "jbl ", "marshall", "freebuds",
            "earbuds", "headphone", "speaker", "keyboard", "mouse", "trackpad", "pencil",
            "键盘", "鼠标", "触控板", "耳机", "音箱", "电视"
        ]
        if excludedKeywords.contains(where: { lower.contains($0) }) {
            return false
        }

        // 3. 协议层放行：Apple Nearby Info (0x10) / Handoff (0x0C) / Nearby Action (0x0F)
        //    （已排除 Mac/iPad/AirPods，基本就是 iPhone / Apple Watch，不受自定义改名影响）
        if isApple, let t = appleType, (t == 0x10 || t == 0x0C || t == 0x0F) {
            return true
        }

        // 4. 名称关键词匹配：iPhone / Apple Watch / 主流安卓手机 / 智能手表与手环
        let includedKeywords = [
            "iphone", "watch", "手表", "手环", "band", "phone", "手机",
            "galaxy", "pixel", "xiaomi", "redmi", "huawei", "honor",
            "oppo", "vivo", "oneplus", "realme", "iqoo", "meizu", "nothing",
            "xperia", "garmin", "amazfit", "coros", "fitbit", "suunto"
        ]
        if includedKeywords.contains(where: { lower.contains($0) }) {
            return true
        }

        return false
    }
}

extension SingleModeBLEScanner: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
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
        Task { @MainActor [weak self] in
            guard let self, self.isActive else {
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
        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }
            if !self.targetDeviceIds.contains(id) {
                self.finishModelProbe(id: id)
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
            // 设备在房间边缘时握手加密超时属于常态：静默回退被动扫描不落盘，并按 2s → 5s → 10s 渐进退避重连，避免后台反复撞连与频繁写盘
            let attempts = (self.consecutiveConnectTimeouts[id] ?? 0) + 1
            self.consecutiveConnectTimeouts[id] = attempts
            let retryDelay: TimeInterval
            switch attempts {
            case 1: retryDelay = 2.0
            case 2: retryDelay = 5.0
            default: retryDelay = 10.0
            }
            self.beginScan()
            self.scheduleReconnect(id: id, delay: retryDelay)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let nsError = error as NSError?
        let isLinkTimeout = (nsError?.domain == CBErrorDomain && nsError?.code == CBError.connectionTimeout.rawValue)
        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }
            if !self.targetDeviceIds.contains(id) {
                self.finishModelProbe(id: id)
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
            // iOS 周期性主动断开属于正常省电行为，静默 0.6s 快速重连不落盘；
            // 仅在链路超时断开（设备确实远离）时保持 1.5s 重连并通知离桌检测
            let reconnectDelay: TimeInterval = isLinkTimeout ? 1.5 : 0.6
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

        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let candidate = Self.isPhoneOrWatchCandidate(
            name: explicitName ?? "",
            isApple: isApple,
            appleType: appleType,
            serviceUUIDs: serviceUUIDs
        )

        let id = peripheral.identifier
        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }

            if self.targetDeviceIds.contains(id) {
                if self.lanYieldedTargetIds.contains(id) {
                    return
                }
                self.peripheralCache[id] = peripheral
                self.onTargetSignal?(id, rssiVal)
                // 仅当设备信号较近 (>= -78 dBm) 时立刻清零退避并抢连；远端边缘弱信号遵守 2s→5s→10s 退避，避免反复加密握手失败
                let inBackoff = (self.consecutiveConnectTimeouts[id] ?? 0) > 0
                if rssiVal >= -78 {
                    self.consecutiveConnectTimeouts.removeValue(forKey: id)
                    self.reconnectTimers[id]?.invalidate()
                    self.reconnectTimers.removeValue(forKey: id)
                } else if inBackoff && self.reconnectTimers[id] != nil {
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
        guard error == nil else { return }
        let rssiVal = RSSI.intValue
        guard rssiVal < 0 && rssiVal > -120 else { return }
        let id = peripheral.identifier
        Task { @MainActor [weak self] in
            guard let self, self.isActive, self.targetDeviceIds.contains(id) else { return }
            self.onTargetSignal?(id, rssiVal)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let id = peripheral.identifier
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.deviceInfoServiceUUID }) else {
            Task { @MainActor [weak self] in
                self?.finishModelProbe(id: id)
            }
            return
        }
        peripheral.discoverCharacteristics([Self.modelNumberCharUUID], for: service)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = peripheral.identifier
        guard error == nil, let char = service.characteristics?.first(where: { $0.uuid == Self.modelNumberCharUUID }) else {
            Task { @MainActor [weak self] in
                self?.finishModelProbe(id: id)
            }
            return
        }
        peripheral.readValue(for: char)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        let model = (error == nil) ? characteristic.value.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let model, !model.isEmpty {
                self.probedModels[id] = model
            }
            self.finishModelProbe(id: id)
            self.emitSortedDevices(force: true)
        }
    }
}
