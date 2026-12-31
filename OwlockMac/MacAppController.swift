import Foundation
import CoreBluetooth
import Combine
import ServiceManagement
import AppKit
import IOKit.pwr_mgt

struct RSSISample: Identifiable {
    let id = UUID()
    let timestamp: Date
    let rssi: Int
}

enum CalibrationPhase: Equatable {
    case idle
    case samplingNear(secondsLeft: Int)
    case waitingForFar
    case walkingToFar(secondsLeft: Int)
    case samplingFar(secondsLeft: Int)
}

@MainActor
final class MacAppController: NSObject, ObservableObject {
    // MARK: - Published State
    @Published var appLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(appLanguage.rawValue, forKey: "owlock_app_language")
            refreshLocalizedEventText()
        }
    }
    @Published var appAppearance: AppAppearance {
        didSet {
            UserDefaults.standard.set(appAppearance.rawValue, forKey: "owlock_app_appearance")
            applyAppAppearance()
        }
    }
    @Published var singleModeDevices: [SingleModeDevice] = []
    @Published var isAddingSingleDevice: Bool = false
    @Published var singleFilterPhonesAndWatchesOnly: Bool = true {
        didSet {
            singleScanner.setFilterPhonesAndWatchesOnly(singleFilterPhonesAndWatchesOnly)
        }
    }
    @Published var singleDiscoveredDevices: [SingleModeDevice] = []

    /// 最多支持绑定的蓝牙钥匙数量（如 iPhone + Apple Watch + 备用机）
    static let maxSingleModeDevices = 3
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "owlock_enabled")
            if isEnabled && !isSyncingUnlockToggles && !unlockOnApproach && !unlockOnInput {
                isSyncingUnlockToggles = true
                unlockOnApproach = true
                unlockOnInput = true
                isSyncingUnlockToggles = false
            }
            if !isEnabled {
                pendingWakeRetryUntil = nil
            }
            updateSystemSleepAssertion()
            resetAutoLockTracking()
        }
    }
    @Published var unlockOnApproach: Bool {
        didSet {
            UserDefaults.standard.set(unlockOnApproach, forKey: "owlock_unlock_on_approach")
            if !isSyncingUnlockToggles && !unlockOnApproach && !unlockOnInput && isEnabled {
                isSyncingUnlockToggles = true
                isEnabled = false
                isSyncingUnlockToggles = false
            }
            updateSystemSleepAssertion()
            resetAutoLockTracking()
        }
    }
    @Published var unlockOnInput: Bool {
        didSet {
            UserDefaults.standard.set(unlockOnInput, forKey: "owlock_unlock_on_input")
            if !unlockOnInput {
                pendingWakeRetryUntil = nil
            }
            if !isSyncingUnlockToggles && !unlockOnApproach && !unlockOnInput && isEnabled {
                isSyncingUnlockToggles = true
                isEnabled = false
                isSyncingUnlockToggles = false
            }
        }
    }

    private var isSyncingUnlockToggles = false

    /// 走近自动亮屏解锁实际生效状态（受主开关“自动解锁 Mac”及暂停状态统一控制）
    private var isApproachUnlockActive: Bool {
        !isPaused && isEnabled && unlockOnApproach
    }

    /// 触碰键鼠自动解锁实际生效状态（受主开关“自动解锁 Mac”及暂停状态统一控制）
    private var isInputUnlockActive: Bool {
        !isPaused && isEnabled && unlockOnInput
    }

    /// 离开自动锁屏实际生效状态（受暂停状态及距离校准状态控制，校准期间绝不误锁屏）
    private var isAutoLockActive: Bool {
        !isPaused && autoLockOnLeave && calibrationPhase == .idle
    }

    var pauseStatusDetail: String {
        if pauseUntilNextLock {
            return appLanguage.t(
                "下次锁屏后将自动恢复",
                "下次鎖屏後將自動恢復",
                "Resumes automatically on next lock"
            )
        }
        if let until = pauseUntil {
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60.0)))
            return appLanguage.t(
                "剩余约 \(mins) 分钟后自动恢复",
                "剩餘約 \(mins) 分鐘後自動恢復",
                "Resumes in ~\(mins) min"
            )
        }
        return appLanguage.t(
            "手动恢复前将暂停自动锁屏与解锁",
            "手動恢復前將暫停自動鎖屏與解鎖",
            "Auto-lock & unlock paused"
        )
    }

    @Published var rssiThreshold: Double {
        didSet {
            UserDefaults.standard.set(rssiThreshold, forKey: "owlock_rssi_threshold")
        }
    }
    @Published var cooldownSeconds: Double {
        didSet {
            UserDefaults.standard.set(cooldownSeconds, forKey: "owlock_cooldown")
            screenMonitor.cooldownSeconds = cooldownSeconds
        }
    }
    @Published var strictManualLock: Bool {
        didSet {
            UserDefaults.standard.set(strictManualLock, forKey: "owlock_strict_manual_lock")
            screenMonitor.strictManualLock = strictManualLock
        }
    }
    @Published var autoLockOnLeave: Bool {
        didSet {
            UserDefaults.standard.set(autoLockOnLeave, forKey: "owlock_auto_lock")
            resetAutoLockTracking()
        }
    }
    @Published var lockRssiThreshold: Double {
        didSet {
            UserDefaults.standard.set(lockRssiThreshold, forKey: "owlock_lock_rssi")
        }
    }
    @Published var autoLockDelaySeconds: Double {
        didSet {
            UserDefaults.standard.set(autoLockDelaySeconds, forKey: "owlock_auto_lock_delay")
            resetAutoLockTracking()
        }
    }
    @Published var preventLockOnDisplayAssertion: Bool {
        didSet {
            UserDefaults.standard.set(preventLockOnDisplayAssertion, forKey: "owlock_prevent_lock_display_assertion")
        }
    }
    @Published var preventLockOnAudioPlayback: Bool {
        didSet {
            UserDefaults.standard.set(preventLockOnAudioPlayback, forKey: "owlock_prevent_lock_audio")
        }
    }
    @Published var pauseMediaOnLeaveLock: Bool {
        didSet {
            UserDefaults.standard.set(pauseMediaOnLeaveLock, forKey: "owlock_pause_media_on_lock")
        }
    }
    @Published var leaveAction: LeaveAction {
        didSet {
            UserDefaults.standard.set(leaveAction.rawValue, forKey: "owlock_leave_action")
        }
    }
    @Published var quietHoursEnabled: Bool {
        didSet {
            UserDefaults.standard.set(quietHoursEnabled, forKey: "owlock_quiet_hours_enabled")
            updateSingleRssiPollInterval()
        }
    }
    @Published var quietStartHour: Int {
        didSet {
            UserDefaults.standard.set(quietStartHour, forKey: "owlock_quiet_start_hour")
            updateSingleRssiPollInterval()
        }
    }
    @Published var quietEndHour: Int {
        didSet {
            UserDefaults.standard.set(quietEndHour, forKey: "owlock_quiet_end_hour")
            updateSingleRssiPollInterval()
        }
    }
    @Published var leaveShortcutName: String {
        didSet {
            UserDefaults.standard.set(leaveShortcutName, forKey: "owlock_leave_shortcut")
        }
    }
    @Published var returnShortcutName: String {
        didSet {
            UserDefaults.standard.set(returnShortcutName, forKey: "owlock_return_shortcut")
        }
    }
    @Published var availableShortcuts: [String] = []
    @Published var unlockStats: UnlockStats = UnlockStats.load()
    @Published var launchAtLogin: Bool = false
    @Published var sudoUnlockEnabled: Bool {
        didSet { UserDefaults.standard.set(sudoUnlockEnabled, forKey: "owlock_sudo_enabled") }
    }
    @Published var isSudoPamInstalled: Bool = false
    @Published var lanConflictDetectionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(lanConflictDetectionEnabled, forKey: "owlock_lan_conflict_enabled")
            if !lanConflictDetectionEnabled && lanSignalRelayEnabled {
                lanSignalRelayEnabled = false
            }
            lanCoordinator.configure(
                discoveryEnabled: lanConflictDetectionEnabled,
                relayEnabled: lanSignalRelayEnabled
            )
            syncLanCoordinatorKeys()
        }
    }
    @Published var lanSignalRelayEnabled: Bool {
        didSet {
            UserDefaults.standard.set(lanSignalRelayEnabled, forKey: "owlock_lan_relay_enabled")
            if lanSignalRelayEnabled && !lanConflictDetectionEnabled {
                lanConflictDetectionEnabled = true
            }
            if !lanSignalRelayEnabled {
                activeLanRelayPeerName = nil
            }
            lanCoordinator.configure(
                discoveryEnabled: lanConflictDetectionEnabled,
                relayEnabled: lanSignalRelayEnabled
            )
            syncLanCoordinatorKeys()
        }
    }
    @Published var lanConflicts: [MacLanCoordinator.ConflictNotice] = []
    @Published var dismissedLanConflictSignature: String? = nil
    @Published var activeLanRelayPeerName: String? = nil

    @Published var isPaused: Bool = false
    @Published var pauseUntil: Date? = nil
    @Published var pauseUntilNextLock: Bool = false
    @Published var isPhoneConnected: Bool = false
    /// 弹窗关闭时不触发 SwiftUI 视图刷新，打开弹窗时统一同步，降低后台常驻 CPU 与内存抖动
    private var isPopoverOpen: Bool = false
    var currentRSSI: Int? = nil {
        willSet {
            if isPopoverOpen && newValue != currentRSSI {
                objectWillChange.send()
            }
        }
    }
    var rssiHistory: [RSSISample] = [] {
        willSet {
            if isPopoverOpen {
                objectWillChange.send()
            }
        }
    }
    @Published var calibrationPhase: CalibrationPhase = .idle {
        didSet {
            updateSingleRssiPollInterval()
            if calibrationPhase == .idle || oldValue == .idle {
                resetAutoLockTracking()
            }
        }
    }
    @Published var calibrationNearAverage: Int? = nil
    @Published var hasPassword: Bool = false
    @Published var isAccessibilityGranted: Bool = false
    @Published var lastEventText: String = "等待中"

    // MARK: - Private
    let updater = MacUpdateManager()
    private var updaterCancellable: AnyCancellable?
    private let screenMonitor = MacScreenMonitor()
    private let sudoServer = SudoAuthServer()
    private let singleScanner = SingleModeBLEScanner()
    private let lanCoordinator = MacLanCoordinator()
    private var lastLanRelayAcceptedAt: Date = .distantPast
    private var lastPublishedActiveLocalFPs: Set<String> = []

    private var pendingWakeReason: String?
    private var pendingWakeRetryUntil: Date?
    var weakSignalSince: Date?
    private var singleWatchdogTimer: Timer?

    private struct SingleKeySignalState {
        var smoother = RSSISmoother()
        var filteredRSSI: Int?
        var rawRSSI: Int?
        var previousRawRSSI: Int?
        var lastSeenAt: Date?
        /// 最近一次收到「本机真实蓝牙」信号的时间（保证本地 BLE 始终优先于局域网协作中继信号）
        var localLastSeenAt: Date?
        var lastTrendProbeAt: Date = .distantPast
        var lastRecoveryAttemptAt: Date = .distantPast
        /// 主动连接因「链路超时」断开的时刻；之后一旦收到足够强的信号即清除
        var linkLostAt: Date?
        /// 每把钥匙独立追踪「离开 → 走近」武装态（如手机 A 放桌上充电，手表 B 带走再回来可独立触发亮屏解锁）
        var isApproachArmed: Bool = false
        /// 本轮锁屏期间是否已确认真正远离过（信号曾跌破 min(解锁,锁屏)-4 dB 或蓝牙断连/静默），用于实现同阈值/交叉阈值下无死循环的动态滞回
        var hasConfirmedDeepDeparture: Bool = false
        var approachAwaySince: Date? = nil
        var consecutiveApproachHits: Int = 0
    }

    private var lastRssiReceivedAt: Date?
    private var singleKeyStates: [UUID: SingleKeySignalState] = [:]
    private var wasPhonePresentInCurrentSession: Bool = false
    private var isApproachArmed: Bool = false
    private var lockedByAutoLeaveAt: Date? = nil
    private var systemSleepAssertionID: IOPMAssertionID = 0
    let logQueue = DispatchQueue(label: "com.owlock.log", qos: .utility)
    private var lastEventMessage: (zhHans: String, zhHant: String, en: String) = ("等待中", "等待中", "Waiting")

    func setStatusMessage(_ zhHans: String, _ zhHant: String, _ en: String) {
        setEventText(zhHans, zhHant, en)
    }

    func setEventText(_ zhHans: String, _ zhHant: String, _ en: String) {
        lastEventMessage = (zhHans, zhHant, en)
        lastEventText = appLanguage.t(zhHans, zhHant, en)
    }

    private func refreshLocalizedEventText() {
        lastEventText = appLanguage.t(lastEventMessage.zhHans, lastEventMessage.zhHant, lastEventMessage.en)
    }

    private func applyAppAppearance() {
        switch appAppearance {
        case .system:
            NSApp?.appearance = nil
        case .light:
            NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private var permissionTimer: Timer?
    private var pauseResumeTimer: Timer?
    var calibrationTimer: Timer?
    var calibrationSamples: [Int] = []
    var calibrationNearSecondsRemaining: Int = 0
    var calibrationWalkSecondsRemaining: Int = 0
    var calibrationFarSecondsRemaining: Int = 0
    private var lastHistorySampleAt: Date = .distantPast
    private var lastAutoLockDeferLogAt: Date = .distantPast
    private var lastQuietHoursSkipLogAt: Date = .distantPast

    private static let singleDeviceDefaultsKey = "owlock_single_device"
    private static let singleDevicesDefaultsKey = "owlock_single_devices"
    private static let singleDeviceAliasesDefaultsKey = "owlock_single_device_aliases"

    var hasActivePairedDevice: Bool {
        !singleModeDevices.isEmpty
    }

    /// 获取某把蓝牙钥匙最近 15 秒内的新鲜信号值（供 UI 卡片显示每把钥匙的实时信号）
    func liveRSSI(forSingleDevice id: UUID) -> Int? {
        guard let state = singleKeyStates[id],
              let lastAt = state.lastSeenAt,
              Date().timeIntervalSince(lastAt) <= 15.0 else {
            return nil
        }
        return state.filteredRSSI ?? state.rawRSSI
    }

    override init() {
        let defaults = UserDefaults.standard
        self.appLanguage = AppLanguage(rawValue: defaults.string(forKey: "owlock_app_language") ?? "") ?? .system
        self.appAppearance = AppAppearance(rawValue: defaults.string(forKey: "owlock_app_appearance") ?? "") ?? .system
        self.isEnabled = defaults.object(forKey: "owlock_enabled") as? Bool ?? true
        self.unlockOnApproach = defaults.object(forKey: "owlock_unlock_on_approach") as? Bool ?? true
        self.unlockOnInput = defaults.object(forKey: "owlock_unlock_on_input") as? Bool ?? true
        self.rssiThreshold = min(-48.0, max(-87.0, defaults.object(forKey: "owlock_rssi_threshold") as? Double ?? -68))
        self.cooldownSeconds = defaults.object(forKey: "owlock_cooldown") as? Double ?? 5
        self.strictManualLock = defaults.object(forKey: "owlock_strict_manual_lock") as? Bool ?? false
        self.autoLockOnLeave = defaults.object(forKey: "owlock_auto_lock") as? Bool ?? true
        self.lockRssiThreshold = min(-48.0, max(-87.0, defaults.object(forKey: "owlock_lock_rssi") as? Double ?? -72))
        let savedAutoLockDelay = defaults.object(forKey: "owlock_auto_lock_delay") as? Double ?? 5.0
        self.autoLockDelaySeconds = (savedAutoLockDelay == 6.0) ? 5.0 : savedAutoLockDelay
        self.preventLockOnDisplayAssertion = defaults.object(forKey: "owlock_prevent_lock_display_assertion") as? Bool ?? false
        self.preventLockOnAudioPlayback = defaults.object(forKey: "owlock_prevent_lock_audio") as? Bool ?? false
        self.pauseMediaOnLeaveLock = defaults.object(forKey: "owlock_pause_media_on_lock") as? Bool ?? false
        self.leaveAction = LeaveAction(rawValue: defaults.string(forKey: "owlock_leave_action") ?? "") ?? .lockAndSleepDisplay
        self.quietHoursEnabled = defaults.object(forKey: "owlock_quiet_hours_enabled") as? Bool ?? false
        self.quietStartHour = defaults.object(forKey: "owlock_quiet_start_hour") as? Int ?? 1
        self.quietEndHour = defaults.object(forKey: "owlock_quiet_end_hour") as? Int ?? 8
        self.leaveShortcutName = defaults.string(forKey: "owlock_leave_shortcut") ?? ""
        self.returnShortcutName = defaults.string(forKey: "owlock_return_shortcut") ?? ""
        self.sudoUnlockEnabled = defaults.object(forKey: "owlock_sudo_enabled") as? Bool ?? false
        self.lanConflictDetectionEnabled = defaults.object(forKey: "owlock_lan_conflict_enabled") as? Bool ?? true
        self.lanSignalRelayEnabled = defaults.object(forKey: "owlock_lan_relay_enabled") as? Bool ?? false

        super.init()

        loadSingleModeDevice()
        applyAppAppearance()
        refreshLocalizedEventText()
        MacPermissionNotifier.shared.setupIfNeeded()
        refreshSystemStatus()

        updaterCancellable = updater.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        updater.onDiagnosticLog = { [weak self] msg in
            self?.logEvent(msg)
        }
        updater.onPrepareForRestart = { [weak self] in
            self?.shutdown()
        }

        singleScanner.onDevicesUpdated = { [weak self] devices in
            guard let self else { return }
            self.singleDiscoveredDevices = devices.map { self.applyingAlias(to: $0) }
        }
        singleScanner.onTargetSignal = { [weak self] id, rssi in
            self?.handleSingleModeSignal(deviceId: id, rawRSSI: rssi)
        }
        singleScanner.onDiagnosticLog = { [weak self] msg in
            self?.logEvent(msg)
        }
        singleScanner.onLinkLost = { [weak self] id in
            guard let self else { return }
            var state = self.singleKeyStates[id] ?? SingleKeySignalState()
            state.linkLostAt = Date()
            self.singleKeyStates[id] = state
        }

        screenMonitor.cooldownSeconds = cooldownSeconds
        screenMonitor.strictManualLock = strictManualLock
        screenMonitor.onWakeAttempt = { [weak self] reason in
            self?.handleWakeAttempt(reason: reason)
        }
        screenMonitor.onCooldownSkipped = { [weak self] remaining in
            guard let self else { return }
            let label = self.screenMonitor.isAutoLeaveCooldown ? "自动锁屏冷却期" : "手动锁屏冷却期"
            self.logEvent(String(format: "处于%@（剩余 %.1f 秒），暂不解锁", label, remaining))
        }
        screenMonitor.onStrictManualLockBlocked = { [weak self] in
            self?.logEvent("严格手动锁屏模式生效中：需手输密码解锁后恢复自动解锁")
        }
        screenMonitor.onLockStateChanged = { [weak self] isLocked in
            guard let self else { return }
            self.pendingWakeRetryUntil = nil
            for key in self.singleKeyStates.keys {
                self.singleKeyStates[key]?.linkLostAt = nil
            }
            self.wasPhonePresentInCurrentSession = false

            if isLocked {
                if self.isPaused && self.pauseUntilNextLock {
                    self.logEvent("检测到锁屏，自动结束「直到下次锁屏」暂停状态")
                    self.resumeAutomation()
                }
                // 仅当由“离开自动锁屏”触发（15 秒内有效）、锁屏时蓝牙未见设备、或当前距离已在远端时立即进入“待走近唤醒”状态；
                // 若设备就放在桌边时手动锁屏或闲置进屏保，保持未武装，绝不原地自动亮屏反复解开
                let now = Date()
                let wasAutoLeave = self.lockedByAutoLeaveAt.map { now.timeIntervalSince($0) <= 15.0 } ?? false
                var anyArmed = false
                for dev in self.singleModeDevices {
                    var state = self.singleKeyStates[dev.id] ?? SingleKeySignalState()
                    let keyAbsent = state.lastSeenAt.map { now.timeIntervalSince($0) > 15.0 } ?? true
                    let keyFar = state.filteredRSSI.map { Double($0) <= self.effectiveApproachAwayThreshold } ?? false
                    let keyDeepFar = state.filteredRSSI.map { Double($0) <= self.deepDepartureThreshold } ?? false
                    state.isApproachArmed = wasAutoLeave || keyAbsent || keyFar
                    state.hasConfirmedDeepDeparture = keyAbsent || keyDeepFar
                    state.approachAwaySince = nil
                    state.consecutiveApproachHits = 0
                    state.linkLostAt = nil
                    self.singleKeyStates[dev.id] = state
                    if state.isApproachArmed { anyArmed = true }
                }
                self.isApproachArmed = anyArmed
                self.lockedByAutoLeaveAt = nil
                if self.isApproachArmed && self.isApproachUnlockActive {
                    self.logEvent("锁屏完成，走近自动亮屏解锁已就绪")
                }
            } else {
                self.isApproachArmed = false
                self.lockedByAutoLeaveAt = nil
                for key in self.singleKeyStates.keys {
                    self.singleKeyStates[key]?.isApproachArmed = false
                    self.singleKeyStates[key]?.hasConfirmedDeepDeparture = false
                    self.singleKeyStates[key]?.approachAwaySince = nil
                    self.singleKeyStates[key]?.consecutiveApproachHits = 0
                }
                // 解锁进入桌面后，必须收到一次“本轮新鲜的实时 RSSI 心跳”才认定设备在桌边
                self.lastRssiReceivedAt = Date()
                // 若应用启动时正处于锁屏态导致未完成新版钥匙串归属交接，解锁回桌面后自动补做一次
                self.prewarmKeychainAccessAfterBinaryChangeIfNeeded()
            }
            self.resetAutoLockTracking()
            self.updateSingleRssiPollInterval()
        }

        sudoServer.onAuthRequest = { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(false)
                    return
                }
                self.handleSudoAuthRequest(completion: completion)
            }
        }
        sudoServer.start()

        lanCoordinator.onConflictsChanged = { [weak self] conflicts in
            guard let self else { return }
            self.lanConflicts = conflicts
            if conflicts.isEmpty {
                self.dismissedLanConflictSignature = nil
                self.activeLanRelayPeerName = nil
            }
        }
        lanCoordinator.onRelayedRSSI = { [weak self] fingerprint, rssi, peerHostName in
            self?.handleLanRelayedRSSI(fingerprint: fingerprint, rssi: rssi, peerHostName: peerHostName)
        }
        lanCoordinator.onRelayedLost = { [weak self] fingerprint, peerHostName in
            self?.handleLanRelayedLost(fingerprint: fingerprint, peerHostName: peerHostName)
        }
        lanCoordinator.onDiagnosticLog = { [weak self] msg in
            self?.logEvent(msg)
        }
        lanCoordinator.configure(
            discoveryEnabled: lanConflictDetectionEnabled,
            relayEnabled: lanSignalRelayEnabled
        )

        startSingleModeMonitoring()
        updateSingleRssiPollInterval()
        prewarmKeychainAccessAfterBinaryChangeIfNeeded()

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = MacUnlocker.isAccessibilityTrusted(prompt: false)
                if self.isAccessibilityGranted != granted {
                    self.isAccessibilityGranted = granted
                }
                MacPermissionNotifier.shared.updateAccessibilityStatus(granted: granted, language: self.appLanguage)
                let btAuth = CBManager.authorization
                MacPermissionNotifier.shared.updateBluetoothStatus(
                    unauthorized: btAuth == .denied || btAuth == .restricted,
                    language: self.appLanguage
                )
            }
        }
    }

    func shutdown() {
        updater.stop()
        permissionTimer?.invalidate()
        permissionTimer = nil
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        singleWatchdogTimer?.invalidate()
        singleWatchdogTimer = nil
        sudoServer.stop()
        lanCoordinator.stop()
        singleScanner.stop()
        if systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
            systemSleepAssertionID = 0
        }
    }

    deinit {
        permissionTimer?.invalidate()
        pauseResumeTimer?.invalidate()
        calibrationTimer?.invalidate()
        singleWatchdogTimer?.invalidate()
        if systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
        }
        sudoServer.stop()
    }

    // MARK: - Public Actions

    func refreshSystemStatus() {
        hasPassword = MacUnlocker.hasSavedPassword()
        let granted = MacUnlocker.isAccessibilityTrusted(prompt: false)
        isAccessibilityGranted = granted
        MacPermissionNotifier.shared.updateAccessibilityStatus(granted: granted, language: appLanguage)
        let btAuth = CBManager.authorization
        MacPermissionNotifier.shared.updateBluetoothStatus(
            unauthorized: btAuth == .denied || btAuth == .restricted,
            language: appLanguage
        )
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        isSudoPamInstalled = Self.checkSudoPamInstalled()
    }

    /// 菜单栏弹窗打开期间，同步最新信号与曲线并按 1.5 秒拉取 RSSI；关闭弹窗后停止 UI 刷新并降频后台测距
    func setPopoverVisible(_ visible: Bool) {
        isPopoverOpen = visible
        if !visible && isAddingSingleDevice {
            cancelAddingSingleDevice()
        }
        updateSingleRssiPollInterval()
        guard visible else { return }
        objectWillChange.send()
    }

    private var isInActiveQuietHours: Bool {
        quietHoursEnabled && MacQuietHours.isInQuietWindow(startHour: quietStartHour, endHour: quietEndHour)
    }

    private func updateSingleRssiPollInterval() {
        if screenMonitor.isScreenLocked {
            // 夜间免亮屏时段内不触发走近自动亮屏，锁屏蓝牙轮询降频至 3.0s 省电（碰键鼠仍直接命中 6s 缓存或即时补读）；
            // 常规时段保持 1.0s 采样（与 iOS 锁屏态 ~1.05s BLE 连接间隔匹配，避免空转排队）
            singleScanner.setRssiPollInterval(isInActiveQuietHours ? 3.0 : 1.0)
        } else if isPopoverOpen || calibrationPhase != .idle {
            singleScanner.setRssiPollInterval(1.5)
        } else {
            singleScanner.setRssiPollInterval(3.0)
        }
    }

    private static let keychainWarmedCDHashKey = "owlock_keychain_warmed_cdhash"
    private var hasAttemptedKeychainPrewarmThisLaunch: Bool = false

    /// 更新或重签后二进制 CDHash 发生变化时，在桌面亮屏阶段完成 1 次钥匙串读取并立即由新版重新写入（严格 ACL 归属接管）：
    /// 即使在系统确认弹窗中直接按回车点「允许」，新版也会立刻将条目切换归属于当前二进制 `cdhash`，
    /// 既保持最严格的钥匙串进程隔离安全性，又彻底杜绝后续锁屏界面背后再次弹窗卡死自动解锁。
    private func prewarmKeychainAccessAfterBinaryChangeIfNeeded() {
        guard hasPassword,
              !hasAttemptedKeychainPrewarmThisLaunch,
              !MacScreenMonitor.queryCurrentLockState() else { return }
        let currentHash = MacUpdateManager.currentBundleCDHash()
        let defaultsKey = Self.keychainWarmedCDHashKey
        if UserDefaults.standard.string(forKey: defaultsKey) == currentHash {
            hasAttemptedKeychainPrewarmThisLaunch = true
            return
        }
        hasAttemptedKeychainPrewarmThisLaunch = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self else { return }
            guard !MacScreenMonitor.queryCurrentLockState() else {
                self.hasAttemptedKeychainPrewarmThisLaunch = false
                return
            }
            let reowned = await Task.detached(priority: .userInitiated) {
                guard let secretData = KeychainHelper.loadData(account: MacUnlocker.passwordKeychainAccount),
                      !secretData.isEmpty else {
                    return false
                }
                return KeychainHelper.reownStrictItem(
                    account: MacUnlocker.passwordKeychainAccount,
                    data: secretData
                )
            }.value
            if reowned {
                UserDefaults.standard.set(currentHash, forKey: defaultsKey)
                self.logEvent("已完成新版钥匙串严格归属交接，后续锁屏自动解锁无需再次验证")
            }
        }
    }

    func savePassword(_ password: String) {
        if MacUnlocker.savePassword(password) {
            hasPassword = true
            UserDefaults.standard.set(MacUpdateManager.currentBundleCDHash(), forKey: Self.keychainWarmedCDHashKey)
            setEventText("开机密码已加密保存至钥匙串", "開機密碼已加密儲存至鑰匙圈", "Password saved to Keychain")
            updateSystemSleepAssertion()
            resetAutoLockTracking()
        }
    }

    func deletePassword() {
        MacUnlocker.deletePassword()
        hasPassword = false
        UserDefaults.standard.removeObject(forKey: Self.keychainWarmedCDHashKey)
        setEventText("已从钥匙串删除保存的开机密码", "已從鑰匙圈刪除儲存的開機密碼", "Password removed from Keychain")
        logEvent("已从钥匙串删除保存的开机密码")
        updateSystemSleepAssertion()
        resetAutoLockTracking()
    }

    func testLockNow() {
        if strictManualLock {
            setEventText(
                "已严格手动锁屏，请手输密码解锁以恢复自动解锁",
                "已嚴格手動鎖屏，請手輸密碼解鎖以恢復自動解鎖",
                "Locked strictly · Enter password to resume auto-unlock"
            )
        } else {
            setEventText(
                "已锁屏，\(Int(cooldownSeconds)) 秒后动键鼠即可测试自动解锁",
                "已鎖屏，\(Int(cooldownSeconds)) 秒後動鍵鼠即可測試自動解鎖",
                "Locked · Touch key/mouse after \(Int(cooldownSeconds))s to test"
            )
        }
        screenMonitor.markManualLock()
        MacUnlocker.lockScreenNow()
    }

    func pauseAutomation(minutes: Int? = nil) {
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        isPaused = true
        pauseUntilNextLock = false
        pendingWakeRetryUntil = nil
        weakSignalSince = nil

        if let minutes {
            let until = Date().addingTimeInterval(TimeInterval(minutes * 60))
            pauseUntil = until
            pauseResumeTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.resumeAutomation()
                }
            }
            setEventText(
                "已暂停感应（\(minutes) 分钟后自动恢复）",
                "已暫停感應（\(minutes) 分鐘後自動恢復）",
                "Paused (resumes in \(minutes) min)"
            )
            logEvent("已暂停自动锁屏与解锁（\(minutes) 分钟后自动恢复）")
        } else {
            pauseUntil = nil
            setEventText("已暂停自动锁屏与解锁", "已暫停自動鎖屏與解鎖", "Auto-lock & unlock paused")
            logEvent("已手动暂停自动锁屏与解锁")
        }
        updateSystemSleepAssertion()
        resetAutoLockTracking()
    }

    func pauseUntilNextLockScreen() {
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        isPaused = true
        pauseUntil = nil
        pauseUntilNextLock = true
        pendingWakeRetryUntil = nil
        weakSignalSince = nil

        setEventText(
            "已暂停感应（下次锁屏后自动恢复）",
            "已暫停感應（下次鎖屏後自動恢復）",
            "Paused (resumes on next lock)"
        )
        logEvent("已暂停自动锁屏与解锁（直到下次锁屏）")
        updateSystemSleepAssertion()
        resetAutoLockTracking()
    }

    func resumeAutomation() {
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        guard isPaused else { return }
        isPaused = false
        pauseUntil = nil
        pauseUntilNextLock = false
        setEventText("已恢复自动锁屏与解锁", "已恢復自動鎖屏與解鎖", "Auto-lock & unlock resumed")
        logEvent("已恢复自动锁屏与解锁")
        updateSystemSleepAssertion()
        resetAutoLockTracking()
    }

    private func recordRSSISample(_ rssi: Int) {
        if case .samplingNear = calibrationPhase {
            calibrationSamples.append(rssi)
        } else if case .samplingFar = calibrationPhase {
            calibrationSamples.append(rssi)
        }
        let now = Date()
        guard now.timeIntervalSince(lastHistorySampleAt) >= 0.8 else { return }
        lastHistorySampleAt = now
        rssiHistory.append(RSSISample(timestamp: now, rssi: rssi))
        let cutoff = now.addingTimeInterval(-60.0)
        if let firstValid = rssiHistory.firstIndex(where: { $0.timestamp >= cutoff }), firstValid > 0 {
            rssiHistory.removeFirst(firstValid)
        }
    }

    // MARK: - BLE Multi-Key Management & Proximity Engine

    func addSingleModeDevice(_ device: SingleModeDevice) {
        let resolvedDevice = applyingAlias(to: device)
        guard !singleModeDevices.contains(where: { $0.id == resolvedDevice.id }) else {
            cancelAddingSingleDevice()
            return
        }
        guard singleModeDevices.count < Self.maxSingleModeDevices else { return }

        singleModeDevices.append(resolvedDevice)
        persistSingleModeDevices()
        isAddingSingleDevice = false
        singleScanner.setDiscoveringNewDevices(false)
        singleScanner.setTargets(Set(singleModeDevices.map { $0.id }))
        singleDiscoveredDevices = []

        var state = SingleKeySignalState()
        let filtered = state.smoother.filter(resolvedDevice.rssi)
        state.filteredRSSI = filtered
        state.rawRSSI = resolvedDevice.rssi
        state.previousRawRSSI = resolvedDevice.rssi
        state.lastSeenAt = Date()
        state.localLastSeenAt = state.lastSeenAt
        singleKeyStates[resolvedDevice.id] = state

        let now = Date()
        lastRssiReceivedAt = now
        if let best = bestFreshFilteredSingleRSSI(now: now) {
            currentRSSI = best
        } else {
            currentRSSI = filtered
        }
        isPhoneConnected = true
        if !screenMonitor.isScreenLocked && !MacScreenMonitor.queryCurrentLockState() && Double(resolvedDevice.rssi) >= lockRssiThreshold {
            wasPhonePresentInCurrentSession = true
        }
        if singleModeDevices.count > 1 {
            setEventText(
                "已添加备用钥匙：\(resolvedDevice.name)（共 \(singleModeDevices.count) 台）",
                "已新增備用鑰匙：\(resolvedDevice.name)（共 \(singleModeDevices.count) 台）",
                "Added key: \(resolvedDevice.name) (\(singleModeDevices.count) total)"
            )
            logEvent("已添加备用钥匙：\(resolvedDevice.name)（当前共 \(singleModeDevices.count) 把钥匙）")
        } else {
            setEventText(
                "已绑定 \(resolvedDevice.name)",
                "已綁定 \(resolvedDevice.name)",
                "Bound \(resolvedDevice.name)"
            )
            logEvent("已绑定蓝牙钥匙：\(resolvedDevice.name)")
        }
        updateSystemSleepAssertion()
        resetAutoLockTracking()
        startSingleWatchdog()
    }

    func startAddingSingleDevice() {
        guard singleModeDevices.count < Self.maxSingleModeDevices else { return }
        isAddingSingleDevice = true
        singleScanner.setDiscoveringNewDevices(true)
        singleScanner.start()
    }

    func cancelAddingSingleDevice() {
        isAddingSingleDevice = false
        singleScanner.setDiscoveringNewDevices(false)
        singleDiscoveredDevices = []
    }

    func renameSingleModeDevice(id: UUID? = nil, _ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetId = id ?? singleModeDevices.first?.id
        guard !trimmed.isEmpty,
              let targetId,
              let idx = singleModeDevices.firstIndex(where: { $0.id == targetId }) else { return }
        singleModeDevices[idx].name = trimmed
        saveSingleDeviceAlias(trimmed, for: targetId)
        persistSingleModeDevices()
        setEventText(
            "已重命名为 \(trimmed)",
            "已重新命名為 \(trimmed)",
            "Renamed to \(trimmed)"
        )
        logEvent("已重命名蓝牙钥匙为：\(trimmed)")
    }

    private func singleDeviceAliases() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.singleDeviceAliasesDefaultsKey) as? [String: String] ?? [:]
    }

    private func saveSingleDeviceAlias(_ name: String, for id: UUID) {
        var aliases = singleDeviceAliases()
        aliases[id.uuidString] = name
        UserDefaults.standard.set(aliases, forKey: Self.singleDeviceAliasesDefaultsKey)
    }

    private func applyingAlias(to device: SingleModeDevice) -> SingleModeDevice {
        var copy = device
        if let alias = singleDeviceAliases()[device.id.uuidString], !alias.isEmpty {
            copy.name = alias
        }
        return copy
    }

    func removeSingleModeDevice(id: UUID) {
        guard let idx = singleModeDevices.firstIndex(where: { $0.id == id }) else { return }
        let removed = singleModeDevices.remove(at: idx)
        singleKeyStates.removeValue(forKey: id)
        persistSingleModeDevices()
        singleScanner.setTargets(Set(singleModeDevices.map { $0.id }))

        if singleModeDevices.isEmpty {
            isAddingSingleDevice = false
            singleScanner.setDiscoveringNewDevices(false)
            singleScanner.clearDiscovered()
            isPhoneConnected = false
            currentRSSI = nil
            rssiHistory.removeAll()
            wasPhonePresentInCurrentSession = false
            isApproachArmed = false
            singleWatchdogTimer?.invalidate()
            singleWatchdogTimer = nil
            weakSignalSince = nil
            updateSystemSleepAssertion()
            setEventText(
                "请选择附近的蓝牙设备",
                "請選擇附近的藍牙裝置",
                "Select a nearby Bluetooth device"
            )
            singleScanner.start()
        } else {
            let now = Date()
            currentRSSI = bestFreshFilteredSingleRSSI(now: now)
            isPhoneConnected = (currentRSSI != nil)
            isApproachArmed = singleKeyStates.values.contains { $0.isApproachArmed }
            setEventText(
                "已移除钥匙：\(removed.name)",
                "已移除鑰匙：\(removed.name)",
                "Removed key: \(removed.name)"
            )
        }
        logEvent("已移除蓝牙钥匙：\(removed.name)")
    }

    func unbindSingleModeDevice() {
        singleModeDevices.removeAll()
        singleKeyStates.removeAll()
        isAddingSingleDevice = false
        persistSingleModeDevices()
        singleScanner.setDiscoveringNewDevices(false)
        singleScanner.setTargets([])
        singleScanner.clearDiscovered()
        isPhoneConnected = false
        currentRSSI = nil
        rssiHistory.removeAll()
        wasPhonePresentInCurrentSession = false
        isApproachArmed = false
        lockedByAutoLeaveAt = nil
        singleWatchdogTimer?.invalidate()
        singleWatchdogTimer = nil
        weakSignalSince = nil
        updateSystemSleepAssertion()
        setEventText(
            "请选择附近的蓝牙设备",
            "請選擇附近的藍牙裝置",
            "Select a nearby Bluetooth device"
        )
        singleScanner.start()
    }

    private func persistSingleModeDevices() {
        if singleModeDevices.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.singleDevicesDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.singleDeviceDefaultsKey)
        } else {
            if let data = try? JSONEncoder().encode(singleModeDevices) {
                UserDefaults.standard.set(data, forKey: Self.singleDevicesDefaultsKey)
            }
            if let first = singleModeDevices.first, let data = try? JSONEncoder().encode(first) {
                UserDefaults.standard.set(data, forKey: Self.singleDeviceDefaultsKey)
            }
        }
        syncLanCoordinatorKeys()
    }

    func dismissLanConflictNotice(_ notice: MacLanCoordinator.ConflictNotice) {
        dismissedLanConflictSignature = notice.signature
    }

    func enableLanSignalRelayFromBanner() {
        lanConflictDetectionEnabled = true
        lanSignalRelayEnabled = true
        dismissedLanConflictSignature = nil
        logEvent("已开启同桌多机信号共享（局域网 Bonjour 协作）")
    }

    private func syncLanCoordinatorKeys(now: Date = Date()) {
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

    private func handleLanRelayedRSSI(fingerprint: String, rssi: Int, peerHostName: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
        let now = Date()
        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            // 本地真实蓝牙始终优先：若过去 4 秒内本机有真实 BLE 信号，则忽略局域网转发值
            if let localSeen = singleKeyStates[dev.id]?.localLastSeenAt,
               now.timeIntervalSince(localSeen) < 4.0 {
                continue
            }
            lastLanRelayAcceptedAt = now
            if activeLanRelayPeerName != peerHostName {
                activeLanRelayPeerName = peerHostName
            }
            handleSingleModeSignal(deviceId: dev.id, rawRSSI: rssi, isLanRelay: true)
        }
    }

    private func handleLanRelayedLost(fingerprint: String, peerHostName: String) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else { return }
        let now = Date()
        for dev in singleModeDevices {
            guard MacLanCoordinator.fingerprint(for: dev.name) == fingerprint else { continue }
            // 仅当本机也没有本地真实蓝牙信号时，随同桌对端一起标记链路断开
            if let localSeen = singleKeyStates[dev.id]?.localLastSeenAt,
               now.timeIntervalSince(localSeen) < 4.0 {
                continue
            }
            var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
            if state.linkLostAt == nil {
                state.linkLostAt = now
                singleKeyStates[dev.id] = state
            }
        }
        if activeLanRelayPeerName == peerHostName {
            activeLanRelayPeerName = nil
        }
    }

    private func loadSingleModeDevice() {
        if let data = UserDefaults.standard.data(forKey: Self.singleDevicesDefaultsKey),
           let list = try? JSONDecoder().decode([SingleModeDevice].self, from: data),
           !list.isEmpty {
            singleModeDevices = list.prefix(Self.maxSingleModeDevices).map { applyingAlias(to: $0) }
            return
        }
        // 自动兼容旧版单设备配置
        if let data = UserDefaults.standard.data(forKey: Self.singleDeviceDefaultsKey),
           let dev = try? JSONDecoder().decode(SingleModeDevice.self, from: data) {
            singleModeDevices = [applyingAlias(to: dev)]
            persistSingleModeDevices()
            return
        }
        singleModeDevices = []
    }

    private func bestFreshFilteredSingleRSSI(now: Date = Date(), maxAge: TimeInterval = 15.0) -> Int? {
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

    private func bestFreshEffectiveSingleKey(now: Date = Date(), maxAge: TimeInterval = 6.0) -> (device: SingleModeDevice, rssi: Int)? {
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

    private func startSingleModeMonitoring() {
        singleKeyStates.removeAll()
        isAddingSingleDevice = false
        currentRSSI = nil
        rssiHistory.removeAll()
        pendingWakeRetryUntil = nil
        weakSignalSince = nil
        wasPhonePresentInCurrentSession = false
        lockedByAutoLeaveAt = nil
        isPhoneConnected = false

        let lockedAtLaunch = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        if lockedAtLaunch {
            for dev in singleModeDevices {
                var state = SingleKeySignalState()
                state.isApproachArmed = true
                singleKeyStates[dev.id] = state
            }
            isApproachArmed = !singleModeDevices.isEmpty
        } else {
            isApproachArmed = false
        }

        singleScanner.setDiscoveringNewDevices(false)
        singleScanner.setTargets(Set(singleModeDevices.map { $0.id }))
        singleScanner.start()
        if !singleModeDevices.isEmpty {
            startSingleWatchdog()
            let summary = singleModeDevices.count > 1
                ? "\(singleModeDevices[0].name) 等 \(singleModeDevices.count) 把钥匙"
                : singleModeDevices[0].name
            setEventText(
                "正在监测 \(summary)",
                "正在監測 \(summary)",
                "Monitoring \(summary)"
            )
        } else {
            setEventText(
                "正在扫描附近蓝牙设备...",
                "正在掃描附近藍牙裝置...",
                "Scanning nearby devices..."
            )
        }
        updateSystemSleepAssertion()
        resetAutoLockTracking()
        syncLanCoordinatorKeys()
    }

    private func startSingleWatchdog() {
        singleWatchdogTimer?.invalidate()
        guard !singleModeDevices.isEmpty else { return }
        singleWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkSingleModeWatchdog()
            }
        }
    }

    private func checkSingleModeWatchdog() {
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
        syncLanCoordinatorKeys(now: now)

        // 多钥匙 OR 规则：只要任意一把钥匙最近有活跃信号，即未全部离开
        let freshestSilence: TimeInterval = singleModeDevices.compactMap { dev in
            singleKeyStates[dev.id]?.lastSeenAt.map { now.timeIntervalSince($0) }
        }.min() ?? 999

        if lockedNow {
            // 跨进/跨出夜间免亮屏时段时自动切换锁屏轮询档位（3.0s <-> 1.0s），无变化时内部直接 O(1) 返回
            updateSingleRssiPollInterval()
            // 每把钥匙独立检测静默/链路超时武装（如手机 A 放桌上充电，手表 B 带走后独立武装，带回 B 即自动亮屏解锁）
            for dev in singleModeDevices {
                var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
                let keySilence = state.lastSeenAt.map { now.timeIntervalSince($0) } ?? 999
                // 锁屏下若超过 6 秒无信号，主动尝试自愈（前 30 秒每 6 秒自救一次，真正长时间离座后退避至每 20 秒，防两台 Mac 互抢连接导致永久“信号无”）
                if keySilence >= 6.0 {
                    let recoveryInterval: TimeInterval = (keySilence < 30.0) ? 6.0 : 20.0
                    if now.timeIntervalSince(state.lastRecoveryAttemptAt) >= recoveryInterval {
                        state.lastRecoveryAttemptAt = now
                        singleScanner.recoverTarget(id: dev.id, forceReconnect: keySilence >= 8.0)
                    }
                }
                let keyLinkLost = state.linkLostAt.map { now.timeIntervalSince($0) >= autoLockDelaySeconds } ?? false
                if keySilence >= 30.0 || keyLinkLost {
                    state.smoother.reset()
                    state.filteredRSSI = nil
                    state.hasConfirmedDeepDeparture = true
                    if !state.isApproachArmed {
                        state.isApproachArmed = true
                        state.approachAwaySince = nil
                        state.consecutiveApproachHits = 0
                        logEvent("钥匙 \(dev.name) 已离开范围，走近自动解锁已就绪")
                    }
                }
                singleKeyStates[dev.id] = state
            }
            isApproachArmed = singleKeyStates.values.contains { $0.isApproachArmed }
            if freshestSilence >= 30.0 {
                if isPhoneConnected {
                    isPhoneConnected = false
                    currentRSSI = nil
                }
            } else if let best = bestFreshFilteredSingleRSSI(now: now) {
                currentRSSI = best
            }
        } else {
            let silenceLimit = max(autoLockDelaySeconds + 10.0, 15.0)
            // 亮屏预警自救：在触达 15 秒判离锁屏前（静默 >= 6.5 秒即介入），主动解除卡死的 .connecting/假在线并刷新扫描，
            // 留出 8+ 秒窗口抢回信号，彻底避免两台 Mac 同绑一台 iPhone 时偶发断流误锁屏
            for dev in singleModeDevices {
                var state = singleKeyStates[dev.id] ?? SingleKeySignalState()
                let keySilence = state.lastSeenAt.map { now.timeIntervalSince($0) } ?? 999
                if keySilence >= 6.5 {
                    let recoveryInterval: TimeInterval = (keySilence < silenceLimit) ? 5.0 : ((keySilence < 60.0) ? 10.0 : 20.0)
                    if now.timeIntervalSince(state.lastRecoveryAttemptAt) >= recoveryInterval {
                        state.lastRecoveryAttemptAt = now
                        singleKeyStates[dev.id] = state
                        singleScanner.recoverTarget(id: dev.id, forceReconnect: true)
                    }
                }
            }
            // 多钥匙下，必须「所有已绑定钥匙」都已超时静默或链路断开/跌破锁屏线，才判定用户离开
            let allKeysGone = singleModeDevices.allSatisfy { dev in
                guard let state = singleKeyStates[dev.id] else { return true }
                let keySilence = state.lastSeenAt.map { now.timeIntervalSince($0) } ?? 999
                if keySilence >= silenceLimit { return true }
                if let lostAt = state.linkLostAt, now.timeIntervalSince(lostAt) >= autoLockDelaySeconds { return true }
                if let f = state.filteredRSSI, Double(f) < lockRssiThreshold, keySilence >= autoLockDelaySeconds { return true }
                return false
            }
            let anyKeyLinkLost = singleModeDevices.contains { dev in
                guard let lostAt = singleKeyStates[dev.id]?.linkLostAt else { return false }
                return now.timeIntervalSince(lostAt) >= autoLockDelaySeconds
            }

            if allKeysGone {
                if isPhoneConnected && freshestSilence >= silenceLimit {
                    isPhoneConnected = false
                    currentRSSI = nil
                }
                if isAutoLockActive
                    && wasPhonePresentInCurrentSession
                    && !(leaveAction == .startScreenSaver && (screenMonitor.isScreenSaverActive || MacScreenMonitor.isScreenSaverWindowOnScreen()))
                    && screenMonitor.currentHardwareIdleSeconds >= requiredIdleSecondsForAutoLock {
                    if let deferReason = autoLockDeferralReason() {
                        logAutoLockDeferredIfNeeded(deferReason)
                        return
                    }
                    isApproachArmed = true
                    for key in singleKeyStates.keys {
                        singleKeyStates[key]?.linkLostAt = nil
                    }
                    logEvent(anyKeyLinkLost ? "蓝牙链路超时断开且键鼠已空闲，已自动锁屏" : "所有钥匙已离开且键鼠已空闲，已自动锁屏")
                    setEventText("设备已离开，已自动锁屏", "裝置已離開，已自動鎖屏", "Devices left, screen locked")
                    executeAutoLeaveLock()
                }
            } else if let best = bestFreshFilteredSingleRSSI(now: now) {
                currentRSSI = best
            }
        }
    }

    private func handleSingleModeSignal(deviceId: UUID, rawRSSI: Int, isLanRelay: Bool = false) {
        guard let device = singleModeDevices.first(where: { $0.id == deviceId }) else { return }
        let now = Date()
        var state = singleKeyStates[deviceId] ?? SingleKeySignalState()
        let prevRaw = state.rawRSSI
        let filteredRSSI = state.smoother.filter(rawRSSI)
        state.previousRawRSSI = prevRaw
        state.rawRSSI = rawRSSI
        state.filteredRSSI = filteredRSSI
        state.lastSeenAt = now
        if !isLanRelay {
            state.localLastSeenAt = now
            if activeLanRelayPeerName != nil {
                activeLanRelayPeerName = nil
            }
            if let fp = MacLanCoordinator.fingerprint(for: device.name) {
                if !lastPublishedActiveLocalFPs.contains(fp) {
                    singleKeyStates[deviceId] = state
                    syncLanCoordinatorKeys(now: now)
                }
                lanCoordinator.publishLocalRSSI(fingerprint: fp, rssi: filteredRSSI)
            }
        }
        state.lastRecoveryAttemptAt = .distantPast
        if state.linkLostAt != nil, Double(max(rawRSSI, filteredRSSI)) >= lockRssiThreshold {
            state.linkLostAt = nil
        }

        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()

        // 功能 1：走近趋势快测 —— 锁屏待解锁状态下若信号相对上一包快速回升 >= 6 dB（但尚未触达解锁线），
        // 0.5 秒后主动补测一次 readRSSI()，不必苦等完整周期，压短揣兜/快步回桌解锁延迟
        if !isLanRelay,
           lockedNow,
           let prev = prevRaw,
           (rawRSSI - prev) >= 6,
           Double(max(rawRSSI, filteredRSSI)) < effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture),
           (isApproachUnlockActive && state.isApproachArmed) || pendingWakeRetryUntil != nil,
           now.timeIntervalSince(state.lastTrendProbeAt) >= 0.8 {
            state.lastTrendProbeAt = now
            singleScanner.readRSSISoon(after: 0.5, for: deviceId)
        }

        singleKeyStates[deviceId] = state
        lastRssiReceivedAt = now

        // 多钥匙聚合：取所有活跃钥匙中信号最强者用于曲线显示、状态栏与离桌判断
        let aggregateFiltered = bestFreshFilteredSingleRSSI(now: now) ?? filteredRSSI
        currentRSSI = aggregateFiltered
        recordRSSISample(aggregateFiltered)

        if !isPhoneConnected {
            isPhoneConnected = true
            setEventText(
                "\(device.name) 在附近",
                "\(device.name) 在附近",
                "\(device.name) nearby"
            )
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
            evaluateSingleKeyApproachUnlock(device: device, rawRSSI: rawRSSI, filteredRSSI: filteredRSSI, effectiveRSSI: effective)
        } else {
            if Double(aggregateFiltered) >= lockRssiThreshold {
                wasPhonePresentInCurrentSession = true
            }
            // 多钥匙防误锁：只要任意一把钥匙信号仍 >= 锁屏阈值，aggregateFiltered 就 >= 锁屏阈值，绝不误锁
            evaluateAutoLock(rssi: aggregateFiltered)
        }
    }

    /// 多钥匙独立评估「离开 → 走近自动亮屏解锁」：
    /// 留在桌边充电的设备 A 不会误触发，而随身带走的设备 B 离开后再走近即可独立触发亮屏解锁
    private func evaluateSingleKeyApproachUnlock(device: SingleModeDevice, rawRSSI: Int, filteredRSSI: Int, effectiveRSSI: Int) {
        guard isApproachUnlockActive,
              hasActivePairedDevice,
              hasPassword else {
            return
        }
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        guard lockedNow else { return }

        var state = singleKeyStates[device.id] ?? SingleKeySignalState()
        let now = Date()

        // 只要锁屏期间信号曾跌破深度离开线（min(解锁,锁屏) - 4 dB），即确认人已真正远离，回桌时严格按用户设定的解锁阈值生效
        if Double(effectiveRSSI) <= deepDepartureThreshold || Double(filteredRSSI) <= deepDepartureThreshold {
            state.hasConfirmedDeepDeparture = true
        }

        if !state.isApproachArmed {
            if Double(effectiveRSSI) <= effectiveApproachAwayThreshold {
                if let since = state.approachAwaySince {
                    if now.timeIntervalSince(since) >= autoLockDelaySeconds {
                        state.isApproachArmed = true
                        state.approachAwaySince = nil
                        state.consecutiveApproachHits = 0
                        logEvent("检测到 \(device.name) 已持续离开桌边 (\(effectiveRSSI) dBm)，走近自动亮屏解锁已就绪")
                    }
                } else {
                    state.approachAwaySince = now
                }
            } else {
                state.approachAwaySince = nil
            }
            singleKeyStates[device.id] = state
            let newArmed = singleKeyStates.values.contains { $0.isApproachArmed }
            if isApproachArmed != newArmed {
                isApproachArmed = newArmed
                updateSingleRssiPollInterval()
            }
            return
        }

        // 严格手动锁屏模式或冷却期内暂不触发
        guard !screenMonitor.isManualLockStrictlyBlocked,
              screenMonitor.remainingCooldownSeconds <= 0 else {
            singleKeyStates[device.id] = state
            return
        }

        let targetRSSI = effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture)
        if Double(effectiveRSSI) >= targetRSSI {
            if isApproachBlockedByQuietHours() {
                state.consecutiveApproachHits = 0
                singleKeyStates[device.id] = state
                return
            }
            // 瞬时命中条件（避免白等 iOS 锁屏 1.05s BLE 连接间隔）：
            // 1) 信号超过阈值 +4 dB；或
            // 2) 原始信号与多包平滑滤波值双双达到阈值（已经过多包滤波证实，绝非单包毛刺）
            let instantHit = Double(effectiveRSSI) >= targetRSSI + 4.0
                || (Double(rawRSSI) >= targetRSSI && Double(filteredRSSI) >= targetRSSI)
            state.consecutiveApproachHits += instantHit ? 2 : 1
            if state.consecutiveApproachHits == 1 {
                singleKeyStates[device.id] = state
                singleScanner.readRSSISoon(after: 0.3, for: device.id)
            } else if state.consecutiveApproachHits >= 2 {
                // 消费本轮所有钥匙的武装状态，防止另一把钥匙在解锁瞬间重复触发
                for key in singleKeyStates.keys {
                    singleKeyStates[key]?.isApproachArmed = false
                    singleKeyStates[key]?.hasConfirmedDeepDeparture = false
                    singleKeyStates[key]?.approachAwaySince = nil
                    singleKeyStates[key]?.consecutiveApproachHits = 0
                }
                isApproachArmed = false

                let saverActive = screenMonitor.isScreenSaverActive || MacScreenMonitor.isScreenSaverWindowOnScreen()
                pendingWakeReason = saverActive ? "approach_screensaver" : "approach_wake"
                performSingleModeUnlock(rssi: effectiveRSSI, deviceName: device.name, isApproachWake: true)
            }
        } else {
            state.consecutiveApproachHits = 0
            singleKeyStates[device.id] = state
        }
    }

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
            logEvent("走近达标 (\(keyLabel)\(rssi) dBm)，正在自动亮屏解锁...")
        } else {
            logEvent("距离达标 (\(keyLabel)\(rssi) dBm)，正在极速解锁...")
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
                        self.recordDesktopUnlockStat(firstRound: attempt <= 1)
                        self.triggerReturnShortcutIfConfigured()
                        let elapsed = Date().timeIntervalSince(unlockStartedAt)
                        let modeTag = attempt <= 1 ? "（首轮命中" : "（次轮兜底命中"
                        let tagWithTime = modeTag + String(format: " · %.1f秒）", elapsed)
                        self.setEventText(
                            "已自动解锁 (\(rssi) dBm)",
                            "已自動解鎖 (\(rssi) dBm)",
                            "Auto-unlocked (\(rssi) dBm)"
                        )
                        self.logEvent("已成功解锁桌面\(tagWithTime)")
                    } else {
                        self.setEventText(
                            "未解开锁屏，请检查密码或权限",
                            "未解開鎖屏，請檢查密碼或權限",
                            "Unlock failed: check password or permission"
                        )
                        self.logEvent("未解开锁屏，请检查密码或权限")
                    }
                }
            }
        )
        if !started {
            setEventText(
                "解锁失败：未找到保存的开机密码",
                "解鎖失敗：未找到儲存的開機密碼",
                "Unlock failed: no saved login password"
            )
        }
    }

    // MARK: - Unlock Flow

    private func handleWakeAttempt(reason: String) {
        guard isInputUnlockActive, !screenMonitor.isManualLockStrictlyBlocked else { return }
        logEvent("检测到唤醒 (\(reason)) · 信号\(currentRSSI.map { "\($0) dBm" } ?? "无")")
        guard !singleModeDevices.isEmpty else {
            setEventText(
                "请先选择蓝牙设备",
                "請先選擇藍牙裝置",
                "Select a Bluetooth device first"
            )
            return
        }
        guard hasPassword else {
            setEventText(
                "唤醒检测到，但未设置开机密码",
                "偵測到喚醒，但未設定開機密碼",
                "Wake detected, but no password saved"
            )
            return
        }
        pendingWakeReason = reason
        if let best = bestFreshEffectiveSingleKey(maxAge: 6.0) {
            if Double(best.rssi) >= rssiThreshold {
                performSingleModeUnlock(rssi: best.rssi, deviceName: best.device.name, isApproachWake: false)
            } else {
                // 信号刚好差一点：给 3 秒重试窗口并立即向所有钥匙补读一次，任意钥匙达标即自动解锁
                pendingWakeRetryUntil = Date().addingTimeInterval(3.0)
                singleScanner.readRSSINow()
                let msg = "设备距离偏远 (\(best.device.name) \(best.rssi) dBm < \(Int(rssiThreshold)) dBm)，3 秒内达标将自动解锁"
                setEventText(
                    msg,
                    "裝置距離偏遠 (\(best.device.name) \(best.rssi) dBm < \(Int(rssiThreshold)) dBm)，3 秒內達標將自動解鎖",
                    "Device too far (\(best.device.name) \(best.rssi) dBm < \(Int(rssiThreshold)) dBm), retrying for 3s"
                )
                logEvent(msg)
            }
        } else {
            pendingWakeRetryUntil = Date().addingTimeInterval(5.0)
            singleScanner.readRSSINow()
            setEventText(
                "屏幕已唤醒，等待蓝牙信号...",
                "螢幕已喚醒，等待藍牙訊號...",
                "Screen awake, waiting for BLE signal..."
            )
        }
    }

    // MARK: - Terminal Sudo Auth Flow

    private func handleSudoAuthRequest(completion: @escaping (Bool) -> Void) {
        guard sudoUnlockEnabled, !isPaused else {
            completion(false)
            return
        }

        guard !singleModeDevices.isEmpty else {
            completion(false)
            return
        }
        if let best = bestFreshEffectiveSingleKey(maxAge: 10.0) {
            if Double(best.rssi) >= rssiThreshold {
                recordSudoUnlockStat()
                logEvent("已授权终端 sudo（\(best.device.name)，\(best.rssi) dBm）")
                setEventText(
                    "已授权终端 sudo（\(best.rssi) dBm）",
                    "已授權終端機 sudo（\(best.rssi) dBm）",
                    "Authorized sudo (\(best.rssi) dBm)"
                )
                completion(true)
            } else {
                logEvent("sudo 拒绝：\(best.device.name) 距离偏远 (\(best.rssi) dBm < \(Int(rssiThreshold)) dBm)")
                setEventText(
                    "设备距离偏远 (\(best.rssi) dBm)，未授权 sudo",
                    "裝置距離偏遠 (\(best.rssi) dBm)，未授權 sudo",
                    "Device too far (\(best.rssi) dBm), sudo denied"
                )
                completion(false)
            }
        } else {
            logEvent("sudo 拒绝：所有已绑定钥匙均未在附近或信号过期")
            setEventText(
                "设备未在附近，sudo 已退回密码",
                "裝置未在附近，sudo 已退回密碼",
                "Device not nearby, sudo fell back to password"
            )
            completion(false)
        }
    }

    // MARK: - Proximity Auto-Lock & Approach Auto-Unlock

    /// 判定“已真正远离”的深度离开阈值（比两根滑块中的较远者再低 4 dB）
    private var deepDepartureThreshold: Double {
        min(rssiThreshold, lockRssiThreshold) - 4.0
    }

    /// 走近无感解锁动态滞回阈值：
    /// - 若本轮锁屏期间已确认真正远离过（跌破深度离开线或蓝牙断连），严格按用户设定的 rssiThreshold 生效（完全支持相等或交叉设定）；
    /// - 若锁屏后从未远离（人停在锁屏边界原地抖动），临时要求超过锁屏线 +4 dB 才自动亮屏，杜绝原地反复锁解
    private func effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: Bool) -> Double {
        if !hasConfirmedDeepDeparture && autoLockOnLeave && rssiThreshold < lockRssiThreshold + 4.0 {
            return min(-48.0, lockRssiThreshold + 4.0)
        }
        return rssiThreshold
    }

    /// 蓝牙不断连情况下判定“已离开桌边”的距离阈值（跌破此值后重新走近即可自动亮屏解锁）
    private var effectiveApproachAwayThreshold: Double {
        if autoLockOnLeave {
            return lockRssiThreshold
        }
        return rssiThreshold - 6.0
    }

    /// 开启“走近自动解锁”时，允许显示器正常息屏与进屏保，但防止 Mac 主机进入深度 CPU 挂起，确保随时走近都能秒亮屏
    private func updateSystemSleepAssertion() {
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

    private func resetAutoLockTracking() {
        weakSignalSince = nil
    }

    /// 检查是否因看剧/会议/演示（阻止息屏断言）或正在播放声音而暂缓自动锁屏
    private func autoLockDeferralReason() -> String? {
        if preventLockOnDisplayAssertion && MacSystemGuard.isDisplaySleepPreventedByOtherApps() {
            return "检测到应用正在阻止息屏（看剧/会议/演示），暂缓自动锁屏"
        }
        if preventLockOnAudioPlayback && MacSystemGuard.isAudioOutputActive() {
            return "检测到正在播放音频，暂缓自动锁屏"
        }
        return nil
    }

    private func logAutoLockDeferredIfNeeded(_ reason: String) {
        let now = Date()
        guard now.timeIntervalSince(lastAutoLockDeferLogAt) >= 60.0 else { return }
        lastAutoLockDeferLogAt = now
        logEvent(reason)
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
            logEvent("夜间免亮屏时段 (\(MacQuietHours.formatHour(quietStartHour))–\(MacQuietHours.formatHour(quietEndHour))) 生效中，已跳过靠近自动亮屏")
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
            logEvent("已触发离开快捷指令：\(leaveName)")
        }
        screenMonitor.markAutoLeaveLock()
        MacUnlocker.performLeaveAction(leaveAction)
    }

    /// 自动锁屏前的最小键鼠空闲秒数：跟随离开确认时长自适应（3s/5s 档位不额外垫高，10s 档位封顶 5s），既防操作中误锁又不拖慢离开锁屏
    private var requiredIdleSecondsForAutoLock: TimeInterval {
        min(autoLockDelaySeconds, 5.0)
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
            if weakSignalSince == nil {
                weakSignalSince = Date()
            } else if let since = weakSignalSince,
                      Date().timeIntervalSince(since) >= autoLockDelaySeconds,
                      screenMonitor.currentHardwareIdleSeconds >= requiredIdleSecondsForAutoLock {
                if let deferReason = autoLockDeferralReason() {
                    logAutoLockDeferredIfNeeded(deferReason)
                    return
                }
                weakSignalSince = nil
                logEvent("信号低于阈值 (\(rssi) < \(Int(lockRssiThreshold)) dBm) 且键鼠空闲，已自动锁屏")
                setEventText(
                    "检测到离开 (\(rssi) dBm)，已自动锁屏",
                    "偵測到離開 (\(rssi) dBm)，已自動鎖屏",
                    "Left desk (\(rssi) dBm), screen locked"
                )
                isApproachArmed = true
                executeAutoLeaveLock()
            }
        } else {
            weakSignalSince = nil
        }
    }
}
