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
    @Published var singleModeDevices: [SingleModeDevice] = []
    @Published var isAddingSingleDevice: Bool = false
    @Published var singleFilterPhonesAndWatchesOnly: Bool = OwlockDefaults.filterPhonesAndWatchesOnly {
        didSet {
            singleScanner.setFilterPhonesAndWatchesOnly(singleFilterPhonesAndWatchesOnly)
        }
    }
    @Published var singleDiscoveredDevices: [SingleModeDevice] = []

    /// 最多支持绑定的蓝牙钥匙数量（如 iPhone + Apple Watch + 备用机）
    static let maxSingleModeDevices = 3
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
            return appLanguage.s("status.resumes_automatically_on_next_lock")
        }
        if let until = pauseUntil {
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60.0)))
            return appLanguage.f("status.resumes_in_min", String(describing: mins))
        }
        return appLanguage.s("status.auto_lock_unlock_paused")
    }

    @Published var rssiThreshold: Double {
        didSet {
            UserDefaults.standard.set(rssiThreshold, forKey: OwlockDefaults.Key.unlockRssiThreshold)
        }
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
        didSet {
            UserDefaults.standard.set(lockRssiThreshold, forKey: OwlockDefaults.Key.lockRssiThreshold)
        }
    }
    @Published var autoLockDelaySeconds: Double {
        didSet {
            UserDefaults.standard.set(autoLockDelaySeconds, forKey: OwlockDefaults.Key.autoLockDelay)
            resetAutoLockTracking()
        }
    }
    @Published var preventLockOnDisplayAssertion: Bool {
        didSet {
            UserDefaults.standard.set(preventLockOnDisplayAssertion, forKey: OwlockDefaults.Key.preventLockOnDisplayAssertion)
        }
    }
    @Published var preventLockOnAudioPlayback: Bool {
        didSet {
            UserDefaults.standard.set(preventLockOnAudioPlayback, forKey: OwlockDefaults.Key.preventLockOnAudioPlayback)
        }
    }
    @Published var pauseMediaOnLeaveLock: Bool {
        didSet {
            UserDefaults.standard.set(pauseMediaOnLeaveLock, forKey: OwlockDefaults.Key.pauseMediaOnLeaveLock)
        }
    }
    @Published var leaveAction: LeaveAction {
        didSet {
            UserDefaults.standard.set(leaveAction.rawValue, forKey: OwlockDefaults.Key.leaveAction)
        }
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
        didSet {
            UserDefaults.standard.set(leaveShortcutName, forKey: OwlockDefaults.Key.leaveShortcut)
        }
    }
    @Published var returnShortcutName: String {
        didSet {
            UserDefaults.standard.set(returnShortcutName, forKey: OwlockDefaults.Key.returnShortcut)
        }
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

    // MARK: - Private
    let updater = MacUpdateManager()
    private var updaterCancellable: AnyCancellable?
    private let screenMonitor = MacScreenMonitor()
    private let sudoServer = SudoAuthServer()
    private let singleScanner = SingleModeBLEScanner()
    private let lanCoordinator = MacLanCoordinator()
    private var lastLanRelayAcceptedAt: Date = .distantPast
    private var lastLanHandoverTransitionAt: Date = .distantPast
    private var lastPublishedActiveLocalFPs: Set<String> = []
    /// 每把钥匙由局域网对端代持蓝牙连接的让渡截止时间（收到对端新鲜信号持续续期 5.5 秒，超时自动瞬间恢复本地 BLE 接管）
    private var lanYieldedUntil: [UUID: Date] = [:]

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
        /// 本轮锁屏期间是否已确认真正远离过（信号持续跌破 min(解锁,锁屏)-6 dB 满 3 秒，或蓝牙断连/静默），用于实现同阈值/交叉阈值下无死循环的动态滞回
        var hasConfirmedDeepDeparture: Bool = false
        var deepDepartureSince: Date? = nil
        var veryDeepDepartureSince: Date? = nil
        var approachAwaySince: Date? = nil
        var consecutiveApproachHits: Int = 0
        /// 锁屏后本地信号持续极弱（<= min(锁屏线-6, -82)）的起始时刻，用于自动释放远距离弱连接方便跨房间另一台 Mac 秒连
        var farWeakWhileLockedSince: Date? = nil
        var hasReleasedWeakThisDeparture: Bool = false
        /// 同局域网共享模式下，主机本地信号变弱（< 锁屏线-2）的起始时刻，用于持续 3 秒后主动让贤交棒给更近的对端 Mac
        var weakForLanHandoverSince: Date? = nil
        var lastLanHandoverAt: Date = .distantPast
    }

    private var singleKeyStates: [UUID: SingleKeySignalState] = [:]
    private var wasPhonePresentInCurrentSession: Bool = false
    private var lockedByAutoLeaveAt: Date? = nil
    /// 追踪由「走近自动亮屏」解开的桌面期间是否发生过真实键鼠操作：
    /// 若全程无人操作就再次锁屏/系统息屏，下一轮锁屏启用临界防循环抑制，避免手机停在临界距离时反复亮屏锁屏
    private var lastApproachUnlockCompletedAt: Date? = nil
    private var userInteractedSinceApproachUnlock: Bool = false
    private var suppressBorderlineApproachInCurrentLock: Bool = false
    private var systemSleepAssertionID: IOPMAssertionID = 0
    let logQueue = DispatchQueue(label: "com.owlock.log", qos: .utility)
    private var lastEventMessage: (key: String, args: [String]) = ("status.waiting", [])

    func setStatusMessage(key: String, _ args: [String] = []) {
        setEventText(key: key, args)
    }

    func setEventText(key: String, _ args: [String] = []) {
        lastEventMessage = (key, args)
        lastEventText = appLanguage.render(key: key, args: args)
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
        let k = OwlockDefaults.Key.self

        self.appLanguage = AppLanguage(rawValue: defaults.string(forKey: k.appLanguage) ?? "") ?? OwlockDefaults.appLanguage
        self.appAppearance = AppAppearance(rawValue: defaults.string(forKey: k.appAppearance) ?? "") ?? OwlockDefaults.appAppearance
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

        super.init()

        loadSingleModeDevice()
        applyAppAppearance()
        refreshLocalizedEventText()
        MacPermissionNotifier.shared.setupIfNeeded()
        refreshSystemStatus()

        updaterCancellable = updater.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        updater.onDiagnosticEvent = { [weak self] key, args, isWarn in
            self?.logEvent(key: key, category: isWarn ? .warn : .info, args: args)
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
        singleScanner.onLinkLost = { [weak self] id in
            guard let self else { return }
            let now = Date()
            // 若该钥匙当前正由局域网对端代持蓝牙，本机刻意让渡后的断链不算真正失联，绝不误触发 5 秒断链锁屏
            if let yieldUntil = self.lanYieldedUntil[id], yieldUntil > now {
                return
            }
            var state = self.singleKeyStates[id] ?? SingleKeySignalState()
            state.linkLostAt = now
            self.singleKeyStates[id] = state
            // 若开启了同局域网共享，本地链路刚断开瞬间立刻向对端请求新鲜信号，无缝接力防交接期误锁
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
            guard let self else { return }
            self.pendingWakeRetryUntil = nil
            for key in self.singleKeyStates.keys {
                self.singleKeyStates[key]?.linkLostAt = nil
            }
            self.wasPhonePresentInCurrentSession = false

            if isLocked {
                if self.isPaused && self.pauseUntilNextLock {
                    self.logEvent(key: "log.pause.ended_on_lock", category: .info)
                    self.resumeAutomation()
                }
                // 仅当由“离开自动锁屏”触发（15 秒内有效）、锁屏时蓝牙未见设备、或当前距离已在远端时立即进入“待走近唤醒”状态；
                // 若设备就放在桌边时手动锁屏或闲置进屏保，保持未武装，绝不原地自动亮屏反复解开
                let now = Date()
                var wasUnattendedApproachSession = false
                if let unlockAt = self.lastApproachUnlockCompletedAt {
                    let elapsed = now.timeIntervalSince(unlockAt)
                    if !self.userInteractedSinceApproachUnlock {
                        if elapsed >= 2.5 && self.screenMonitor.currentHardwareIdleSeconds < elapsed - 2.0 {
                            self.userInteractedSinceApproachUnlock = true
                        } else {
                            wasUnattendedApproachSession = true
                        }
                    }
                }
                self.lastApproachUnlockCompletedAt = nil
                self.userInteractedSinceApproachUnlock = false
                self.suppressBorderlineApproachInCurrentLock = wasUnattendedApproachSession

                let wasAutoLeave = self.lockedByAutoLeaveAt.map { now.timeIntervalSince($0) <= 15.0 } ?? false
                var anyArmed = false
                for dev in self.singleModeDevices {
                    var state = self.singleKeyStates[dev.id] ?? SingleKeySignalState()
                    let keyAbsent = state.lastSeenAt.map { now.timeIntervalSince($0) > 15.0 } ?? true
                    let keyFar = state.filteredRSSI.map { Double($0) <= self.effectiveApproachAwayThreshold } ?? false
                    let keyDeepFar = state.filteredRSSI.map { Double($0) <= self.deepDepartureThreshold } ?? false
                    state.isApproachArmed = wasAutoLeave || keyAbsent || keyFar
                    state.hasConfirmedDeepDeparture = !wasUnattendedApproachSession && (keyAbsent || keyDeepFar)
                    state.deepDepartureSince = nil
                    state.veryDeepDepartureSince = nil
                    state.approachAwaySince = nil
                    state.consecutiveApproachHits = 0
                    state.linkLostAt = nil
                    state.farWeakWhileLockedSince = nil
                    state.hasReleasedWeakThisDeparture = false
                    self.singleKeyStates[dev.id] = state
                    if state.isApproachArmed { anyArmed = true }
                }
                self.lockedByAutoLeaveAt = nil
                if self.isApproachUnlockActive {
                    if wasUnattendedApproachSession {
                        self.logEvent(key: "log.approach.unattended_suppressed", category: .info)
                    } else if anyArmed {
                        self.logEvent(key: "log.approach.ready_after_lock", category: .info)
                    }
                }
            } else {
                self.lockedByAutoLeaveAt = nil
                self.suppressBorderlineApproachInCurrentLock = false
                for key in self.singleKeyStates.keys {
                    self.singleKeyStates[key]?.isApproachArmed = false
                    self.singleKeyStates[key]?.hasConfirmedDeepDeparture = false
                    self.singleKeyStates[key]?.deepDepartureSince = nil
                    self.singleKeyStates[key]?.veryDeepDepartureSince = nil
                    self.singleKeyStates[key]?.approachAwaySince = nil
                    self.singleKeyStates[key]?.consecutiveApproachHits = 0
                    self.singleKeyStates[key]?.farWeakWhileLockedSince = nil
                    self.singleKeyStates[key]?.hasReleasedWeakThisDeparture = false
                }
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
                self.logEvent(key: "log.keychain.reowned", category: .info)
            }
        }
    }

    func savePassword(_ password: String) {
        if MacUnlocker.savePassword(password) {
            hasPassword = true
            UserDefaults.standard.set(MacUpdateManager.currentBundleCDHash(), forKey: Self.keychainWarmedCDHashKey)
            setEventText(key: "status.password_saved_to_keychain")
            updateSystemSleepAssertion()
            resetAutoLockTracking()
        }
    }

    func deletePassword() {
        MacUnlocker.deletePassword()
        hasPassword = false
        UserDefaults.standard.removeObject(forKey: Self.keychainWarmedCDHashKey)
        setEventText(key: "status.password_removed_from_keychain")
        logEvent(key: "log.password.deleted", category: .info)
        updateSystemSleepAssertion()
        resetAutoLockTracking()
    }

    func testLockNow() {
        if strictManualLock {
            setEventText(key: "status.locked_strictly_enter_password_to")
        } else {
            setEventText(key: "status.locked_touch_key_mouse_after", [String(describing: Int(cooldownSeconds))])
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
            setEventText(key: "status.paused_resumes_in_min", [String(describing: minutes)])
            logEvent(key: "log.pause.timed", category: .info, args: [String(minutes)])
        } else {
            pauseUntil = nil
            setEventText(key: "status.auto_lock_unlock_paused_2")
            logEvent(key: "log.pause.manual", category: .info)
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

        setEventText(key: "status.paused_resumes_on_next_lock")
        logEvent(key: "log.pause.until_lock", category: .info)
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
        setEventText(key: "status.auto_lock_unlock_resumed")
        logEvent(key: "log.pause.resumed", category: .info)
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
            setEventText(key: "status.added_key_total", [String(describing: resolvedDevice.name), String(describing: singleModeDevices.count)])
            logEvent(key: "log.device.added_backup", category: .info, args: [resolvedDevice.name, String(singleModeDevices.count)])
        } else {
            setEventText(key: "status.bound", [String(describing: resolvedDevice.name)])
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
        setEventText(key: "status.renamed_to", [String(describing: trimmed)])
        logEvent(key: "log.device.renamed", category: .info, args: [trimmed])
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
            singleWatchdogTimer?.invalidate()
            singleWatchdogTimer = nil
            weakSignalSince = nil
            updateSystemSleepAssertion()
            setEventText(key: "status.select_a_nearby_bluetooth_device")
            singleScanner.start()
        } else {
            let now = Date()
            currentRSSI = bestFreshFilteredSingleRSSI(now: now)
            isPhoneConnected = (currentRSSI != nil)
            setEventText(key: "status.removed_key", [String(describing: removed.name)])
        }
        logEvent(key: "log.device.removed", category: .info, args: [removed.name])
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
        lockedByAutoLeaveAt = nil
        singleWatchdogTimer?.invalidate()
        singleWatchdogTimer = nil
        weakSignalSince = nil
        updateSystemSleepAssertion()
        setEventText(key: "status.select_a_nearby_bluetooth_device")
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
        logEvent(key: "log.lan.relay_enabled", category: .info)
    }

    /// 一键拉开解锁与锁屏阈值至安全间隔（8 dB），优先向下调远锁屏线，撞底时再上调解锁线
    func applyRecommendedThresholdGap() {
        let minSafeGap = OwlockDefaults.recommendedThresholdGap
        let targetLock = (rssiThreshold - minSafeGap).rounded()
        if targetLock >= OwlockDefaults.minRssiThreshold {
            lockRssiThreshold = targetLock
        } else {
            lockRssiThreshold = OwlockDefaults.minRssiThreshold
            rssiThreshold = OwlockDefaults.clampRssi(OwlockDefaults.minRssiThreshold + minSafeGap)
        }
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

    private func handleLanRelayedRSSI(fingerprint: String, rssi: Int, peerHostName: String, peerId: String) {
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

    private func handleLanRelayedLost(fingerprint: String, peerHostName: String) {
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
    private func handleLanPeerYieldedBLE(fingerprint: String, peerHostName: String) {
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

    private func refreshLanYieldedTargets(now: Date = Date()) {
        guard lanConflictDetectionEnabled, lanSignalRelayEnabled else {
            lanYieldedUntil.removeAll()
            singleScanner.setLanYieldedTargets([])
            return
        }
        lanYieldedUntil = lanYieldedUntil.filter { $0.value > now }
        singleScanner.setLanYieldedTargets(Set(lanYieldedUntil.keys))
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
        }

        singleScanner.setDiscoveringNewDevices(false)
        singleScanner.setTargets(Set(singleModeDevices.map { $0.id }))
        singleScanner.start()
        if !singleModeDevices.isEmpty {
            startSingleWatchdog()
            let summary = singleModeDevices.count > 1
                ? "\(singleModeDevices[0].name) 等 \(singleModeDevices.count) 把钥匙"
                : singleModeDevices[0].name
            setEventText(key: "status.monitoring", [String(describing: summary)])
        } else {
            setEventText(key: "status.scanning_nearby_devices")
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
                    state.deepDepartureSince = nil
                    state.veryDeepDepartureSince = nil
                    suppressBorderlineApproachInCurrentLock = false
                    if !state.isApproachArmed {
                        state.isApproachArmed = true
                        state.approachAwaySince = nil
                        state.consecutiveApproachHits = 0
                        logEvent(key: "log.approach.key_away", category: .lock, args: [dev.name])
                    }
                }
                singleKeyStates[dev.id] = state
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
            let hasSharedRelayPeer = lanConflictDetectionEnabled
                && lanSignalRelayEnabled
                && lanConflicts.contains(where: { $0.peerRelayEnabled })
            let hasActiveRelayPeer = hasSharedRelayPeer
                && lanConflicts.contains(where: { $0.peerRelayEnabled && $0.peerHoldingActiveBLE })
            let inLanHandoverGrace = lanConflictDetectionEnabled
                && lanSignalRelayEnabled
                && now.timeIntervalSince(lastLanHandoverTransitionAt) < 10.0
            let silenceLimit = max(autoLockDelaySeconds + 10.0, 15.0) + ((hasActiveRelayPeer || inLanHandoverGrace) ? 5.0 : 0.0)
            let linkLostGrace: TimeInterval = (hasSharedRelayPeer || inLanHandoverGrace)
                ? max(autoLockDelaySeconds, 10.0)
                : autoLockDelaySeconds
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
                if let lostAt = state.linkLostAt, now.timeIntervalSince(lostAt) >= linkLostGrace { return true }
                if let f = state.filteredRSSI, Double(f) < lockRssiThreshold, keySilence >= autoLockDelaySeconds { return true }
                return false
            }
            let anyKeyLinkLost = singleModeDevices.contains { dev in
                guard let lostAt = singleKeyStates[dev.id]?.linkLostAt else { return false }
                return now.timeIntervalSince(lostAt) >= linkLostGrace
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
                    if let deferReasonKey = autoLockDeferralReasonKey() {
                        logAutoLockDeferredIfNeeded(deferReasonKey)
                        return
                    }
                    for key in singleKeyStates.keys {
                        singleKeyStates[key]?.linkLostAt = nil
                    }
                    logEvent(key: anyKeyLinkLost ? "log.lock.link_lost" : "log.lock.all_keys_gone", category: .lock)
                    setEventText(key: "status.devices_left_screen_locked")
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
        let lockedNow = screenMonitor.isScreenLocked || MacScreenMonitor.queryCurrentLockState()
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

                // 同局域网共享主机「弱信号主动让贤」：
                // 仅当存在同局域网共享对端、且主机自身信号持续 3 秒弱于 (锁屏线 - 2 dB) 时，短暂让出蓝牙 4 秒给对端就近接管（15 秒冷却防乒乓）
                let hasSharedPeer = lanConflictDetectionEnabled
                    && lanSignalRelayEnabled
                    && lanConflicts.contains(where: { $0.peerRelayEnabled })
                if hasSharedPeer && Double(filteredRSSI) < lockRssiThreshold - 2.0 {
                    if let since = state.weakForLanHandoverSince {
                        if now.timeIntervalSince(since) >= 3.0 && now.timeIntervalSince(state.lastLanHandoverAt) >= 15.0 {
                            state.weakForLanHandoverSince = nil
                            state.lastLanHandoverAt = now
                            lanCoordinator.publishLocalKeyYield(fingerprint: fp)
                            lanYieldedUntil[deviceId] = now.addingTimeInterval(4.0)
                            refreshLanYieldedTargets(now: now)
                        }
                    } else {
                        state.weakForLanHandoverSince = now
                    }
                } else {
                    state.weakForLanHandoverSince = nil
                }
            }

            // 锁屏后跨房间远距离弱信号主动放手（仅本次离开触发 1 次，避免单机反复断连）：
            // 当已锁屏且本地信号持续 5 秒 <= min(锁屏线 - 6, -82 dBm) 时，主动断开弱连接让另一房间的 Mac 秒速就近接管
            let farReleaseThreshold = min(lockRssiThreshold - 6.0, -82.0)
            if lockedNow && Double(filteredRSSI) <= farReleaseThreshold {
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
            } else if Double(filteredRSSI) >= lockRssiThreshold {
                state.farWeakWhileLockedSince = nil
                state.hasReleasedWeakThisDeparture = false
            }
        }
        state.lastRecoveryAttemptAt = .distantPast
        if state.linkLostAt != nil, Double(max(rawRSSI, filteredRSSI)) >= lockRssiThreshold {
            state.linkLostAt = nil
        }

        // 功能 1：走近趋势快测 —— 锁屏待解锁状态下若信号相对上一包快速回升 >= 6 dB（但尚未触达解锁线），
        // 0.5 秒后主动补测一次 readRSSI()，不必苦等完整周期，压短揣兜/快步回桌解锁延迟
        if !isLanRelay,
           lockedNow,
           let prev = prevRaw,
           (rawRSSI - prev) >= 6,
           Double(max(rawRSSI, filteredRSSI)) < effectiveApproachUnlockThreshold(
               hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
               suppressedBorderline: suppressBorderlineApproachInCurrentLock
           ),
           (isApproachUnlockActive && state.isApproachArmed) || pendingWakeRetryUntil != nil,
           now.timeIntervalSince(state.lastTrendProbeAt) >= 0.8 {
            state.lastTrendProbeAt = now
            singleScanner.readRSSISoon(after: 0.5, for: deviceId)
        }

        singleKeyStates[deviceId] = state

        // 多钥匙聚合：取所有活跃钥匙中信号最强者用于曲线显示、状态栏与离桌判断
        let aggregateFiltered = bestFreshFilteredSingleRSSI(now: now) ?? filteredRSSI
        currentRSSI = aggregateFiltered
        recordRSSISample(aggregateFiltered)

        if !isPhoneConnected {
            isPhoneConnected = true
            setEventText(key: "status.nearby", [String(describing: device.name)])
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

        // 深度离开判定去毛刺：需平滑信号持续跌破 min(解锁,锁屏) - 6 dB 满 3 秒，才确认人已真正远离（防单包毛刺提前解除滞回保护）
        if Double(filteredRSSI) <= deepDepartureThreshold {
            if let since = state.deepDepartureSince {
                if now.timeIntervalSince(since) >= 3.0 {
                    state.hasConfirmedDeepDeparture = true
                }
            } else {
                state.deepDepartureSince = now
            }
        } else {
            state.deepDepartureSince = nil
        }

        // 若本轮处于「无人操作自动回锁」防循环抑制态，仅在真正彻底离开房间（平滑信号持续极弱 <= min(锁屏线-10, -82) 满 5 秒，或蓝牙静默断开）时才解除抑制
        if suppressBorderlineApproachInCurrentLock {
            let veryDeepThreshold = min(lockRssiThreshold - 10.0, -82.0)
            if Double(filteredRSSI) <= veryDeepThreshold {
                if let since = state.veryDeepDepartureSince {
                    if now.timeIntervalSince(since) >= 5.0 {
                        suppressBorderlineApproachInCurrentLock = false
                        state.hasConfirmedDeepDeparture = true
                        state.veryDeepDepartureSince = nil
                    }
                } else {
                    state.veryDeepDepartureSince = now
                }
            } else {
                state.veryDeepDepartureSince = nil
            }
        }

        if !state.isApproachArmed {
            if Double(effectiveRSSI) <= effectiveApproachAwayThreshold {
                if let since = state.approachAwaySince {
                    if now.timeIntervalSince(since) >= autoLockDelaySeconds {
                        state.isApproachArmed = true
                        state.approachAwaySince = nil
                        state.consecutiveApproachHits = 0
                        logEvent(key: "log.approach.key_sustained_away", category: .lock, args: [device.name, String(effectiveRSSI)])
                    }
                } else {
                    state.approachAwaySince = now
                }
            } else {
                state.approachAwaySince = nil
            }
            singleKeyStates[device.id] = state
            return
        }

        // 严格手动锁屏模式或冷却期内暂不触发
        guard !screenMonitor.isManualLockStrictlyBlocked,
              screenMonitor.remainingCooldownSeconds <= 0 else {
            singleKeyStates[device.id] = state
            return
        }

        let targetRSSI = effectiveApproachUnlockThreshold(
            hasConfirmedDeepDeparture: state.hasConfirmedDeepDeparture,
            suppressedBorderline: suppressBorderlineApproachInCurrentLock
        )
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
                    singleKeyStates[key]?.deepDepartureSince = nil
                    singleKeyStates[key]?.veryDeepDepartureSince = nil
                    singleKeyStates[key]?.approachAwaySince = nil
                    singleKeyStates[key]?.consecutiveApproachHits = 0
                }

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
                        self.setEventText(key: "status.auto_unlocked_dbm", [String(describing: rssi)])
                        self.logEvent(key: "log.unlock.success", category: .unlock, args: [modeKey, String(format: "%.1f", elapsed)])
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

    // MARK: - Unlock Flow

    private func handleWakeAttempt(reason: String) {
        guard isInputUnlockActive, !screenMonitor.isManualLockStrictlyBlocked else { return }
        let freshBest = bestFreshEffectiveSingleKey(maxAge: 6.0)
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
                setEventText(key: "log.wake.too_far", [String(describing: best.device.name), String(describing: best.rssi), String(describing: Int(rssiThreshold))])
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
                logEvent(key: "log.sudo.authorized", category: .sudo, args: [best.device.name, String(best.rssi)])
                setEventText(key: "status.authorized_sudo_dbm", [String(describing: best.rssi)])
                completion(true)
            } else {
                logEvent(key: "log.sudo.denied_far", category: .warn, args: [best.device.name, String(best.rssi), String(Int(rssiThreshold))])
                setEventText(key: "status.device_too_far_dbm_sudo", [String(describing: best.rssi)])
                completion(false)
            }
        } else {
            logEvent(key: "log.sudo.denied_missing", category: .warn)
            setEventText(key: "status.device_not_nearby_sudo_fell")
            completion(false)
        }
    }

    // MARK: - Proximity Auto-Lock & Approach Auto-Unlock

    /// 判定“已真正远离”的深度离开阈值（比两根滑块中的较远者再低 4 dB）
    private var deepDepartureThreshold: Double {
        min(rssiThreshold, lockRssiThreshold) - 6.0
    }

    /// 走近无感解锁动态滞回阈值：
    /// - 若上一轮自动解锁全程无人碰键鼠即被回锁（suppressedBorderline），要求明显贴近桌边（>= max(解锁+6, 锁屏+8)）才再次自动亮屏，杜绝临界点反复亮屏；
    /// - 若锁屏后尚未确认真正深度离开（持续跌破深度离开线 3 秒或断连），临时要求超过锁屏线 +6 dB 才自动亮屏，挡住室内静态波动；
    /// - 真正离开再回来时，严格按用户设定的 rssiThreshold 生效
    private func effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: Bool, suppressedBorderline: Bool) -> Double {
        if suppressedBorderline {
            let raised = autoLockOnLeave
                ? max(rssiThreshold + 6.0, lockRssiThreshold + 8.0)
                : rssiThreshold + 6.0
            return min(-48.0, raised)
        }
        if !hasConfirmedDeepDeparture && autoLockOnLeave && rssiThreshold < lockRssiThreshold + 6.0 {
            return min(-48.0, lockRssiThreshold + 6.0)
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
                if let deferReasonKey = autoLockDeferralReasonKey() {
                    logAutoLockDeferredIfNeeded(deferReasonKey)
                    return
                }
                weakSignalSince = nil
                logEvent(key: "log.lock.weak_signal", category: .lock, args: [String(rssi), String(Int(lockRssiThreshold))])
                setEventText(key: "status.left_desk_dbm_screen_locked", [String(describing: rssi)])
                executeAutoLeaveLock()
            }
        } else {
            weakSignalSince = nil
        }
    }
}
