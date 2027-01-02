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
final class MacAppController: ObservableObject {
    typealias LogEntry = EventLogStore.LogEntry

    /// 最多支持绑定的蓝牙钥匙数量（如 iPhone + Apple Watch + 备用机）
    static let maxSingleModeDevices = 3

    // MARK: - Published State

    @Published var appLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(appLanguage.rawValue, forKey: OwlockDefaults.Key.appLanguage)
            refreshLocalizedEventText()
        }
    }
    @Published var appAppearance: AppAppearance {
        didSet {
            UserDefaults.standard.set(appAppearance.rawValue, forKey: OwlockDefaults.Key.appAppearance)
            applyAppAppearance()
        }
    }
    @Published var debugTraceEnabled: Bool {
        didSet {
            UserDefaults.standard.set(debugTraceEnabled, forKey: OwlockDefaults.Key.debugTraceEnabled)
            DebugTrace.shared.setEnabled(debugTraceEnabled, sessionSummary: debugSessionSummary())
        }
    }
    @Published var singleModeDevices: [SingleModeDevice] = []
    @Published var isAddingSingleDevice: Bool = false
    @Published var singleFilterPhonesAndWatchesOnly: Bool = OwlockDefaults.filterPhonesAndWatchesOnly {
        didSet {
            singleScanner.setFilterPhonesAndWatchesOnly(singleFilterPhonesAndWatchesOnly)
        }
    }
    @Published var singleDiscoveredDevices: [SingleModeDevice] = []

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: OwlockDefaults.Key.unlockEnabled)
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
            updateSingleRssiPollInterval()
            resetAutoLockTracking()
        }
    }
    @Published var unlockOnApproach: Bool {
        didSet {
            UserDefaults.standard.set(unlockOnApproach, forKey: OwlockDefaults.Key.unlockOnApproach)
            if !isSyncingUnlockToggles && !unlockOnApproach && !unlockOnInput && isEnabled {
                isSyncingUnlockToggles = true
                isEnabled = false
                isSyncingUnlockToggles = false
            }
            updateSystemSleepAssertion()
            updateSingleRssiPollInterval()
            resetAutoLockTracking()
        }
    }
    @Published var unlockOnInput: Bool {
        didSet {
            UserDefaults.standard.set(unlockOnInput, forKey: OwlockDefaults.Key.unlockOnInput)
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

    @Published var rssiThreshold: Double {
        didSet { UserDefaults.standard.set(rssiThreshold, forKey: OwlockDefaults.Key.unlockRssiThreshold) }
    }
    @Published var cooldownSeconds: Double {
        didSet {
            UserDefaults.standard.set(cooldownSeconds, forKey: OwlockDefaults.Key.manualLockCooldown)
            screenMonitor.cooldownSeconds = cooldownSeconds
        }
    }
    @Published var strictManualLock: Bool {
        didSet {
            UserDefaults.standard.set(strictManualLock, forKey: OwlockDefaults.Key.strictManualLock)
            screenMonitor.strictManualLock = strictManualLock
        }
    }
    @Published var autoLockOnLeave: Bool {
        didSet {
            UserDefaults.standard.set(autoLockOnLeave, forKey: OwlockDefaults.Key.autoLockOnLeave)
            resetAutoLockTracking()
        }
    }
    @Published var lockRssiThreshold: Double {
        didSet { UserDefaults.standard.set(lockRssiThreshold, forKey: OwlockDefaults.Key.lockRssiThreshold) }
    }
    @Published var autoLockDelaySeconds: Double {
        didSet {
            UserDefaults.standard.set(autoLockDelaySeconds, forKey: OwlockDefaults.Key.autoLockDelay)
            resetAutoLockTracking()
        }
    }
    @Published var preventLockOnDisplayAssertion: Bool {
        didSet { UserDefaults.standard.set(preventLockOnDisplayAssertion, forKey: OwlockDefaults.Key.preventLockOnDisplayAssertion) }
    }
    @Published var preventLockOnAudioPlayback: Bool {
        didSet { UserDefaults.standard.set(preventLockOnAudioPlayback, forKey: OwlockDefaults.Key.preventLockOnAudioPlayback) }
    }
    @Published var pauseMediaOnLeaveLock: Bool {
        didSet { UserDefaults.standard.set(pauseMediaOnLeaveLock, forKey: OwlockDefaults.Key.pauseMediaOnLeaveLock) }
    }
    @Published var leaveAction: LeaveAction {
        didSet { UserDefaults.standard.set(leaveAction.rawValue, forKey: OwlockDefaults.Key.leaveAction) }
    }
    @Published var quietHoursEnabled: Bool {
        didSet {
            UserDefaults.standard.set(quietHoursEnabled, forKey: OwlockDefaults.Key.quietHoursEnabled)
            updateSingleRssiPollInterval()
        }
    }
    @Published var quietStartHour: Int {
        didSet {
            UserDefaults.standard.set(quietStartHour, forKey: OwlockDefaults.Key.quietStartHour)
            updateSingleRssiPollInterval()
        }
    }
    @Published var quietEndHour: Int {
        didSet {
            UserDefaults.standard.set(quietEndHour, forKey: OwlockDefaults.Key.quietEndHour)
            updateSingleRssiPollInterval()
        }
    }
    @Published var leaveShortcutName: String {
        didSet { UserDefaults.standard.set(leaveShortcutName, forKey: OwlockDefaults.Key.leaveShortcut) }
    }
    @Published var returnShortcutName: String {
        didSet { UserDefaults.standard.set(returnShortcutName, forKey: OwlockDefaults.Key.returnShortcut) }
    }
    @Published var availableShortcuts: [String] = []
    @Published var unlockStats: UnlockStats = UnlockStats.load()
    @Published var launchAtLogin: Bool = false
    @Published var sudoUnlockEnabled: Bool {
        didSet { UserDefaults.standard.set(sudoUnlockEnabled, forKey: OwlockDefaults.Key.sudoUnlockEnabled) }
    }
    @Published var isSudoPamInstalled: Bool = false
    @Published var lanConflictDetectionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(lanConflictDetectionEnabled, forKey: OwlockDefaults.Key.lanConflictDetectionEnabled)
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
            UserDefaults.standard.set(lanSignalRelayEnabled, forKey: OwlockDefaults.Key.lanSignalRelayEnabled)
            if lanSignalRelayEnabled && !lanConflictDetectionEnabled {
                lanConflictDetectionEnabled = true
            }
            if !lanSignalRelayEnabled {
                activeLanRelayPeerName = nil
                lanYieldedUntil.removeAll()
                singleScanner.setLanYieldedTargets([])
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

    // MARK: - Derived Policy & Effective Flags

    var proximityPolicy: ProximityPolicy {
        ProximityPolicy(
            unlockRssiThreshold: rssiThreshold,
            lockRssiThreshold: lockRssiThreshold,
            autoLockOnLeave: autoLockOnLeave,
            autoLockDelaySeconds: autoLockDelaySeconds
        )
    }

    var hasActivePairedDevice: Bool {
        !singleModeDevices.isEmpty
    }

    /// 走近自动亮屏解锁实际生效状态（受主开关“自动解锁 Mac”及暂停状态统一控制）
    var isApproachUnlockActive: Bool {
        !isPaused && isEnabled && unlockOnApproach
    }

    /// 触碰键鼠自动解锁实际生效状态（受主开关“自动解锁 Mac”及暂停状态统一控制）
    var isInputUnlockActive: Bool {
        !isPaused && isEnabled && unlockOnInput
    }

    /// 离开自动锁屏实际生效状态（受暂停状态及距离校准状态控制，校准期间绝不误锁屏）
    var isAutoLockActive: Bool {
        !isPaused && autoLockOnLeave && calibrationPhase == .idle
    }

    var isInActiveQuietHours: Bool {
        quietHoursEnabled && MacQuietHours.isInQuietWindow(startHour: quietStartHour, endHour: quietEndHour)
    }

    var pauseStatusDetail: String {
        if pauseUntilNextLock {
            return appLanguage.s("status.resumes_automatically_on_next_lock")
        }
        if let until = pauseUntil {
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60.0)))
            return appLanguage.f("status.resumes_in_min", String(mins))
        }
        return appLanguage.s("status.auto_lock_unlock_paused")
    }

    // MARK: - Subsystems & Shared State

    let updater = MacUpdateManager()
    let screenMonitor = MacScreenMonitor()
    let sudoServer = SudoAuthServer()
    let singleScanner = SingleModeBLEScanner()
    let lanCoordinator = MacLanCoordinator()
    let eventLogStore = EventLogStore()

    private var isSyncingUnlockToggles = false
    private var updaterCancellable: AnyCancellable?
    private var permissionTimer: Timer?
    private var pauseResumeTimer: Timer?
    private var lastHistorySampleAt: Date = .distantPast
    private var hasAttemptedKeychainPrewarmThisLaunch: Bool = false
    private var lastEventMessage: (key: String, args: [String]) = ("status.waiting", [])

    var lastLanRelayAcceptedAt: Date = .distantPast
    var lastLanHandoverTransitionAt: Date = .distantPast
    var lastPublishedActiveLocalFPs: Set<String> = []
    /// 每把钥匙由局域网对端代持蓝牙连接的让渡截止时间（收到对端新鲜信号持续续期 5.5 秒，超时自动瞬间恢复本地 BLE 接管）
    var lanYieldedUntil: [UUID: Date] = [:]

    var pendingWakeReason: String?
    var pendingWakeRetryUntil: Date?
    var weakSignalSince: Date?
    var singleWatchdogTimer: Timer?

    struct SingleKeySignalState {
        var smoother = RSSISmoother()
        var filteredRSSI: Int?
        var rawRSSI: Int?
        var lastSeenAt: Date?
        /// 最近一次收到「本机真实蓝牙」信号的时间（保证本地 BLE 始终优先于局域网协作中继信号）
        var localLastSeenAt: Date?
        /// 最近一次「本机真实蓝牙」的有效信号强度（绝不被局域网中继包覆盖）
        var localEffectiveRSSI: Int?
        /// 最近一次「本机真实蓝牙」的平滑滤波信号强度（绝不被局域网中继包覆盖，供 sudo 等高权限鉴权防单包尖峰）
        var localFilteredRSSI: Int?
        var lastTrendProbeAt: Date = .distantPast
        var lastRecoveryAttemptAt: Date = .distantPast
        /// 主动连接因「链路超时」断开的时刻；之后一旦收到足够强的信号即清除
        var linkLostAt: Date?
        /// 每把钥匙独立追踪「离开 → 走近」武装态（如手机 A 放桌上充电，手表 B 带走再回来可独立触发亮屏解锁）
        var isApproachArmed: Bool = false
        /// 本轮锁屏期间是否已确认真正远离过（信号持续跌破深度离开线满 3 秒，或蓝牙断连/静默），用于动态滞回防循环
        var hasConfirmedDeepDeparture: Bool = false
        var deepDepartureSince: Date? = nil
        var approachAwaySince: Date? = nil
        var consecutiveApproachHits: Int = 0
        /// 锁屏让渡态下纯被动扫描首次达标的时间戳（用于 2.5 秒内二包确认后再接管蓝牙，防止单包远场毛刺抢连）
        var lastYieldedPassiveHitAt: Date? = nil
        /// 锁屏后本地信号持续极弱的起始时刻，用于自动释放远距离弱连接方便跨房间另一台 Mac 秒连
        var farWeakWhileLockedSince: Date? = nil
        var hasReleasedWeakThisDeparture: Bool = false
        /// 同局域网共享模式下，主机本地信号变弱的起始时刻，用于持续 2 秒后主动让贤交棒给更近的对端 Mac
        var weakForLanHandoverSince: Date? = nil
        var lastLanHandoverAt: Date = .distantPast
        /// 锁屏待解锁端收到对端非贴脸信号后的本地探距窗口状态（避免被对端弱信号死锁本机蓝牙，同时防稳态反复打扰对端）
        var lockedLanProbeWindowStart: Date? = nil
        var lastLanProbeRequestedAt: Date = .distantPast
        var lastLanProbePeerRSSI: Int? = nil
    }

    var singleKeyStates: [UUID: SingleKeySignalState] = [:]
    var wasPhonePresentInCurrentSession: Bool = false
    var lockedByAutoLeaveAt: Date? = nil
    /// 追踪由「走近自动亮屏」解开的桌面期间是否发生过真实键鼠操作：
    /// 若全程无人操作就再次锁屏/系统息屏，下一轮锁屏启用临界防循环抑制，避免手机停在临界距离时反复亮屏锁屏
    var lastApproachUnlockCompletedAt: Date? = nil
    var userInteractedSinceApproachUnlock: Bool = false
    var suppressBorderlineApproachInCurrentLock: Bool = false
    var unattendedSuppressedAt: Date? = nil
    var systemSleepAssertionID: IOPMAssertionID = 0
    var lastAutoLockDeferLogAt: Date = .distantPast
    var lastQuietHoursSkipLogAt: Date = .distantPast

    var calibrationTimer: Timer?
    var calibrationSamples: [Int] = []
    var calibrationNearSecondsRemaining: Int = 0
    var calibrationWalkSecondsRemaining: Int = 0
    var calibrationFarSecondsRemaining: Int = 0

    // MARK: - Lifecycle

    init() {
        let defaults = UserDefaults.standard
        let k = OwlockDefaults.Key.self

        self.appLanguage = AppLanguage(rawValue: defaults.string(forKey: k.appLanguage) ?? "") ?? OwlockDefaults.appLanguage
        self.appAppearance = AppAppearance(rawValue: defaults.string(forKey: k.appAppearance) ?? "") ?? OwlockDefaults.appAppearance
        self.debugTraceEnabled = OwlockDefaults.bool(k.debugTraceEnabled, default: OwlockDefaults.debugTraceEnabled, in: defaults)
        self.isEnabled = OwlockDefaults.bool(k.unlockEnabled, default: OwlockDefaults.unlockEnabled, in: defaults)
        self.unlockOnApproach = OwlockDefaults.bool(k.unlockOnApproach, default: OwlockDefaults.unlockOnApproach, in: defaults)
        self.unlockOnInput = OwlockDefaults.bool(k.unlockOnInput, default: OwlockDefaults.unlockOnInput, in: defaults)
        self.rssiThreshold = OwlockDefaults.clampRssi(
            OwlockDefaults.double(k.unlockRssiThreshold, default: OwlockDefaults.unlockRssiThreshold, in: defaults)
        )
        self.cooldownSeconds = OwlockDefaults.double(k.manualLockCooldown, default: OwlockDefaults.manualLockCooldownSeconds, in: defaults)
        self.strictManualLock = OwlockDefaults.bool(k.strictManualLock, default: OwlockDefaults.strictManualLock, in: defaults)
        self.autoLockOnLeave = OwlockDefaults.bool(k.autoLockOnLeave, default: OwlockDefaults.autoLockOnLeave, in: defaults)
        self.lockRssiThreshold = OwlockDefaults.clampRssi(
            OwlockDefaults.double(k.lockRssiThreshold, default: OwlockDefaults.lockRssiThreshold, in: defaults)
        )
        let savedAutoLockDelay = OwlockDefaults.double(k.autoLockDelay, default: OwlockDefaults.autoLockDelaySeconds, in: defaults)
        self.autoLockDelaySeconds = (savedAutoLockDelay == 6.0) ? OwlockDefaults.autoLockDelaySeconds : savedAutoLockDelay
        self.preventLockOnDisplayAssertion = OwlockDefaults.bool(k.preventLockOnDisplayAssertion, default: OwlockDefaults.preventLockOnDisplayAssertion, in: defaults)
        self.preventLockOnAudioPlayback = OwlockDefaults.bool(k.preventLockOnAudioPlayback, default: OwlockDefaults.preventLockOnAudioPlayback, in: defaults)
        self.pauseMediaOnLeaveLock = OwlockDefaults.bool(k.pauseMediaOnLeaveLock, default: OwlockDefaults.pauseMediaOnLeaveLock, in: defaults)
        self.leaveAction = LeaveAction(rawValue: defaults.string(forKey: k.leaveAction) ?? "") ?? OwlockDefaults.leaveAction
        self.quietHoursEnabled = OwlockDefaults.bool(k.quietHoursEnabled, default: OwlockDefaults.quietHoursEnabled, in: defaults)
        self.quietStartHour = OwlockDefaults.int(k.quietStartHour, default: OwlockDefaults.quietStartHour, in: defaults)
        self.quietEndHour = OwlockDefaults.int(k.quietEndHour, default: OwlockDefaults.quietEndHour, in: defaults)
        self.leaveShortcutName = OwlockDefaults.string(k.leaveShortcut, default: OwlockDefaults.leaveShortcutName, in: defaults)
        self.returnShortcutName = OwlockDefaults.string(k.returnShortcut, default: OwlockDefaults.returnShortcutName, in: defaults)
        self.sudoUnlockEnabled = OwlockDefaults.bool(k.sudoUnlockEnabled, default: OwlockDefaults.sudoUnlockEnabled, in: defaults)
        self.lanConflictDetectionEnabled = OwlockDefaults.bool(k.lanConflictDetectionEnabled, default: OwlockDefaults.lanConflictDetectionEnabled, in: defaults)
        self.lanSignalRelayEnabled = OwlockDefaults.bool(k.lanSignalRelayEnabled, default: OwlockDefaults.lanSignalRelayEnabled, in: defaults)

        loadSingleModeDevice()
        applyAppAppearance()
        refreshLocalizedEventText()
        MacPermissionNotifier.shared.setupIfNeeded()
        refreshSystemStatus()

        updaterCancellable = updater.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        updater.appLanguageProvider = { [weak self] in
            self?.appLanguage ?? .system
        }
        updater.onDiagnosticEvent = { [weak self] key, args, isWarn in
            self?.logEvent(key: key, category: isWarn ? .warn : .info, args: args)
        }
        updater.onPrepareForRestart = { [weak self] in
            self?.shutdown()
        }

        bindProximityCallbacks()
        bindLanCoordinatorCallbacks()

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

        startSingleModeMonitoring()
        updateSingleRssiPollInterval()
        prewarmKeychainAccessAfterBinaryChangeIfNeeded()
        DebugTrace.shared.setEnabled(debugTraceEnabled)
        DebugTrace.shared.logSessionStart(debugSessionSummary())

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
        let updater = self.updater
        let lanCoordinator = self.lanCoordinator
        let singleScanner = self.singleScanner
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                updater.stop()
                lanCoordinator.stop()
                singleScanner.stop()
            }
        } else {
            Task { @MainActor in
                updater.stop()
                lanCoordinator.stop()
                singleScanner.stop()
            }
        }
    }

    // MARK: - Event Text & Appearance

    func setEventText(key: String, _ args: [String] = []) {
        lastEventMessage = (key, args)
        lastEventText = appLanguage.render(key: key, args: args)
    }

    func clearStaleLockWakeEventTextIfNeeded() {
        guard lastEventMessage.key == "status.screen_awake_waiting_for_ble"
            || lastEventMessage.key == "log.wake.too_far" else { return }
        if singleModeDevices.count > 1 {
            setEventText(key: "status.monitoring_multi_keys", [singleModeDevices[0].name, String(singleModeDevices.count)])
        } else if let first = singleModeDevices.first {
            setEventText(key: "status.monitoring", [first.name])
        } else {
            setEventText(key: "status.scanning_nearby_devices")
        }
    }

    private func refreshLocalizedEventText() {
        lastEventText = appLanguage.render(key: lastEventMessage.key, args: lastEventMessage.args)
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

    func updateSingleRssiPollInterval() {
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
        if lockedNow {
            // 夜间免亮屏时段内不触发走近自动亮屏，锁屏蓝牙轮询降频至 3.0s 省电；常规时段保持 1.0s 采样
            singleScanner.setRssiPollInterval(isInActiveQuietHours ? 3.0 : 1.0)
        } else if isPopoverOpen || calibrationPhase != .idle {
            singleScanner.setRssiPollInterval(1.5)
        } else {
            singleScanner.setRssiPollInterval(3.0)
        }
        syncLockedYieldedPassiveScan(lockedNow: lockedNow)
    }

    /// 更新或重签后二进制 CDHash 发生变化时，在桌面亮屏阶段完成 1 次钥匙串读取并立即由新版重新写入（严格 ACL 归属接管），
    /// 既保持最严格的钥匙串进程隔离安全性，又彻底杜绝后续锁屏界面背后再次弹窗卡死自动解锁。
    func prewarmKeychainAccessAfterBinaryChangeIfNeeded() {
        guard hasPassword,
              !hasAttemptedKeychainPrewarmThisLaunch,
              !MacScreenMonitor.queryCurrentLockState() else { return }
        let currentHash = LocalCodeSigner.currentBundleCDHash()
        let defaultsKey = OwlockDefaults.Key.keychainWarmedCDHash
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
                self.logEvent(key: "log.keychain.reowned", category: .info)
            }
        }
    }

    func savePassword(_ password: String) {
        if MacUnlocker.savePassword(password) {
            hasPassword = true
            UserDefaults.standard.set(LocalCodeSigner.currentBundleCDHash(), forKey: OwlockDefaults.Key.keychainWarmedCDHash)
            setEventText(key: "status.password_saved_to_keychain")
            updateSystemSleepAssertion()
            resetAutoLockTracking()
        }
    }

    func deletePassword() {
        MacUnlocker.deletePassword()
        hasPassword = false
        UserDefaults.standard.removeObject(forKey: OwlockDefaults.Key.keychainWarmedCDHash)
        setEventText(key: "status.password_removed_from_keychain")
        logEvent(key: "log.password.deleted", category: .info)
        updateSystemSleepAssertion()
        resetAutoLockTracking()
    }

    func testLockNow() {
        if strictManualLock {
            setEventText(key: "status.locked_strictly_enter_password_to")
        } else {
            setEventText(key: "status.locked_touch_key_mouse_after", [String(Int(cooldownSeconds))])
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
            pauseUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
            pauseResumeTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.resumeAutomation()
                }
            }
            setEventText(key: "status.paused_resumes_in_min", [String(minutes)])
            logEvent(key: "log.pause.timed", category: .info, args: [String(minutes)])
        } else {
            pauseUntil = nil
            setEventText(key: "status.auto_lock_unlock_paused_2")
            logEvent(key: "log.pause.manual", category: .info)
        }
        updateSystemSleepAssertion()
        updateSingleRssiPollInterval()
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

        setEventText(key: "status.paused_resumes_on_next_lock")
        logEvent(key: "log.pause.until_lock", category: .info)
        updateSystemSleepAssertion()
        updateSingleRssiPollInterval()
        resetAutoLockTracking()
    }

    func resumeAutomation() {
        pauseResumeTimer?.invalidate()
        pauseResumeTimer = nil
        guard isPaused else { return }
        isPaused = false
        pauseUntil = nil
        pauseUntilNextLock = false
        setEventText(key: "status.auto_lock_unlock_resumed")
        logEvent(key: "log.pause.resumed", category: .info)
        updateSystemSleepAssertion()
        updateSingleRssiPollInterval()
        resetAutoLockTracking()
    }

    func recordRSSISample(_ rssi: Int) {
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

    /// 一键拉开解锁与锁屏阈值至安全间隔（8 dB），优先向下调远锁屏线，撞底时再上调解锁线
    func applyRecommendedThresholdGap() {
        var policy = proximityPolicy
        policy.applyRecommendedThresholdGap()
        lockRssiThreshold = policy.lockRssiThreshold
        rssiThreshold = policy.unlockRssiThreshold
    }

    // MARK: - BLE Multi-Key Device Management

    /// 获取某把蓝牙钥匙最近 15 秒内的新鲜信号值（供 UI 卡片显示每把钥匙的实时信号）
    func liveRSSI(forSingleDevice id: UUID) -> Int? {
        guard let state = singleKeyStates[id],
              let lastAt = state.lastSeenAt,
              Date().timeIntervalSince(lastAt) <= 15.0 else {
            return nil
        }
        return state.filteredRSSI ?? state.rawRSSI
    }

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
        state.lastSeenAt = Date()
        state.localLastSeenAt = state.lastSeenAt
        state.localEffectiveRSSI = max(resolvedDevice.rssi, filtered)
        state.localFilteredRSSI = filtered
        singleKeyStates[resolvedDevice.id] = state

        let now = Date()
        currentRSSI = bestFreshFilteredSingleRSSI(now: now) ?? filtered
        isPhoneConnected = true
        if !screenMonitor.isScreenLocked && !MacScreenMonitor.queryCurrentLockState() && Double(resolvedDevice.rssi) >= lockRssiThreshold {
            wasPhonePresentInCurrentSession = true
        }
        if singleModeDevices.count > 1 {
            setEventText(key: "status.added_key_total", [resolvedDevice.name, String(singleModeDevices.count)])
            logEvent(key: "log.device.added_backup", category: .info, args: [resolvedDevice.name, String(singleModeDevices.count)])
        } else {
            setEventText(key: "status.bound", [resolvedDevice.name])
            logEvent(key: "log.device.bound", category: .info, args: [resolvedDevice.name])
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
        setEventText(key: "status.renamed_to", [trimmed])
        logEvent(key: "log.device.renamed", category: .info, args: [trimmed])
    }

    func removeSingleModeDevice(id: UUID) {
        guard let idx = singleModeDevices.firstIndex(where: { $0.id == id }) else { return }
        if calibrationPhase != .idle {
            cancelCalibration()
        }
        let removed = singleModeDevices.remove(at: idx)
        singleKeyStates.removeValue(forKey: id)
        lanYieldedUntil.removeValue(forKey: id)
        persistSingleModeDevices()
        singleScanner.setTargets(Set(singleModeDevices.map { $0.id }))
        refreshLanYieldedTargets()

        if singleModeDevices.isEmpty {
            resetAfterClearingAllDevices()
        } else {
            let now = Date()
            currentRSSI = bestFreshFilteredSingleRSSI(now: now)
            isPhoneConnected = (currentRSSI != nil)
            setEventText(key: "status.removed_key", [removed.name])
        }
        logEvent(key: "log.device.removed", category: .info, args: [removed.name])
    }

    func unbindSingleModeDevice() {
        if calibrationPhase != .idle {
            cancelCalibration()
        }
        singleModeDevices.removeAll()
        singleKeyStates.removeAll()
        lanYieldedUntil.removeAll()
        persistSingleModeDevices()
        singleScanner.setTargets([])
        refreshLanYieldedTargets()
        resetAfterClearingAllDevices()
    }

    private func resetAfterClearingAllDevices() {
        isAddingSingleDevice = false
        singleScanner.setDiscoveringNewDevices(false)
        singleScanner.clearDiscovered()
        isPhoneConnected = false
        currentRSSI = nil
        rssiHistory.removeAll()
        wasPhonePresentInCurrentSession = false
        lockedByAutoLeaveAt = nil
        suppressBorderlineApproachInCurrentLock = false
        unattendedSuppressedAt = nil
        pendingWakeRetryUntil = nil
        singleWatchdogTimer?.invalidate()
        singleWatchdogTimer = nil
        weakSignalSince = nil
        updateSystemSleepAssertion()
        updateSingleRssiPollInterval()
        setEventText(key: "status.select_a_nearby_bluetooth_device")
        singleScanner.start()
    }

    private func singleDeviceAliases() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: OwlockDefaults.Key.singleDeviceAliases) as? [String: String] ?? [:]
    }

    private func saveSingleDeviceAlias(_ name: String, for id: UUID) {
        var aliases = singleDeviceAliases()
        aliases[id.uuidString] = name
        UserDefaults.standard.set(aliases, forKey: OwlockDefaults.Key.singleDeviceAliases)
    }

    func applyingAlias(to device: SingleModeDevice) -> SingleModeDevice {
        var copy = device
        if let alias = singleDeviceAliases()[device.id.uuidString], !alias.isEmpty {
            copy.name = alias
        }
        return copy
    }

    private func persistSingleModeDevices() {
        if singleModeDevices.isEmpty {
            UserDefaults.standard.removeObject(forKey: OwlockDefaults.Key.singleDevices)
            UserDefaults.standard.removeObject(forKey: OwlockDefaults.Key.singleDevice)
        } else {
            if let data = try? JSONEncoder().encode(singleModeDevices) {
                UserDefaults.standard.set(data, forKey: OwlockDefaults.Key.singleDevices)
            }
            if let first = singleModeDevices.first, let data = try? JSONEncoder().encode(first) {
                UserDefaults.standard.set(data, forKey: OwlockDefaults.Key.singleDevice)
            }
        }
        syncLanCoordinatorKeys()
    }

    private func loadSingleModeDevice() {
        if let data = UserDefaults.standard.data(forKey: OwlockDefaults.Key.singleDevices),
           let list = try? JSONDecoder().decode([SingleModeDevice].self, from: data),
           !list.isEmpty {
            singleModeDevices = list.prefix(Self.maxSingleModeDevices).map { applyingAlias(to: $0) }
            return
        }
        // 自动兼容旧版单设备配置
        if let data = UserDefaults.standard.data(forKey: OwlockDefaults.Key.singleDevice),
           let dev = try? JSONDecoder().decode(SingleModeDevice.self, from: data) {
            singleModeDevices = [applyingAlias(to: dev)]
            persistSingleModeDevices()
            return
        }
        singleModeDevices = []
    }
}
