import Foundation
import AppKit
import CoreGraphics
import IOKit

private enum ScreenSaverSharedState {
    private static let lock = NSLock()
    private static var willStopAt: Date? = nil

    static func markStarted() {
        lock.lock()
        willStopAt = nil
        lock.unlock()
    }

    static func markWillStop() {
        lock.lock()
        if willStopAt == nil {
            willStopAt = Date()
        }
        lock.unlock()
    }

    static func markStopped() {
        lock.lock()
        willStopAt = nil
        lock.unlock()
    }

    static func currentWillStopAt() -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return willStopAt
    }
}

/// 仅在锁屏 / 屏保期间运行的 2ms 高精度物理 Enter 键锁存器：
/// 解决后台菜单栏应用进入 App Nap 后 RunLoop Timer 被合并（200~500ms 才触发一次），导致短促敲击 Enter（50~80ms）抬手后漏检的问题
private enum EnterKeyLatch {
    private static let lock = NSLock()
    private static var lastDownAt: Date? = nil
    private static var burstStartAt: Date? = nil

    static func sampleNow() {
        // 36 = 主回车 Return, 76 = 小键盘 Enter, 52 = MacBook Fn+Return
        let down = CGEventSource.keyState(.hidSystemState, key: 36)
            || CGEventSource.keyState(.combinedSessionState, key: 36)
            || CGEventSource.keyState(.hidSystemState, key: 76)
            || CGEventSource.keyState(.combinedSessionState, key: 76)
            || CGEventSource.keyState(.hidSystemState, key: 52)
            || CGEventSource.keyState(.combinedSessionState, key: 52)
        guard down else { return }
        let now = Date()
        lock.lock()
        if let prev = lastDownAt, now.timeIntervalSince(prev) <= 0.35 {
            lastDownAt = now
        } else {
            burstStartAt = now
            lastDownAt = now
        }
        lock.unlock()
    }

    static func recentBurstStart(within maxAge: TimeInterval = 0.90) -> Date? {
        sampleNow()
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        guard let last = lastDownAt, now.timeIntervalSince(last) <= maxAge else {
            return nil
        }
        return burstStartAt ?? last
    }

    static func clear() {
        lock.lock()
        lastDownAt = nil
        burstStartAt = nil
        lock.unlock()
    }
}

/// 监听 Mac 锁屏、屏保、屏幕唤醒以及锁屏界面下的物理键鼠唤醒活动（内核 IOHIDSystem 级别，不受锁屏 SecureEventInput 屏蔽键盘事件影响）
@MainActor
final class MacScreenMonitor {
    var onWakeAttempt: ((String) -> Void)?
    var onLockStateChanged: ((Bool) -> Void)?
    var onCooldownSkipped: ((TimeInterval) -> Void)?
    var onStrictManualLockBlocked: (() -> Void)?

    private(set) var isScreenLocked: Bool = false
    private(set) var isScreenSaverActive: Bool = false
    private(set) var isManualLockStrictlyBlocked: Bool = false

    nonisolated static func saverWillStopTimestamp() -> Date? {
        ScreenSaverSharedState.currentWillStopAt()
    }

    /// 供解锁引擎在等待密码框期间持续复查物理 Enter 锁存器，防止快速点按时 HIDIdleTime 领先于 keyState 更新导致漏捕
    nonisolated static func hadRecentPhysicalEnterKey(within maxAge: TimeInterval = 0.90) -> Bool {
        EnterKeyLatch.recentBurstStart(within: maxAge) != nil
    }
    private(set) var lastWakeInputAt: Date?
    private(set) var lastWakeUsedKeyboard: Bool = true
    private(set) var lastWakeUsedEnterKey: Bool = false
    /// 仅在“手动锁屏 / 离开自动锁屏”时记录冷却起点；闲置自动进入屏保不设冷却期，随按随解
    private var lastManualLockAt: Date?
    private var pendingAutoLeaveLockAt: Date?
    private var strictBlockedLoggedInCurrentLock: Bool = false
    var cooldownSeconds: TimeInterval = OwlockDefaults.manualLockCooldownSeconds
    var strictManualLock: Bool = OwlockDefaults.strictManualLock

    private var lastTriggerAt: Date = .distantPast
    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval = 0
    private let enterLatchQueue = DispatchQueue(label: "com.owlock.enter-latch", qos: .userInteractive)
    private var enterLatchTimer: DispatchSourceTimer?
    private var appNapActivity: NSObjectProtocol?
    private var previousIdleTime: TimeInterval = 0
    private var lastUnlockedIdleTime: TimeInterval = 0
    private var hidService: io_service_t = 0

    init() {
        self.hidService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        self.isScreenLocked = Self.queryCurrentLockState()
        let saverVisible = Self.isScreenSaverWindowOnScreen()
        self.isScreenSaverActive = saverVisible
        if saverVisible {
            ScreenSaverSharedState.markStarted()
        } else {
            ScreenSaverSharedState.markStopped()
        }
        setupObservers()
        syncHighPrecisionLockMonitoring()
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        pollTimer?.invalidate()
        enterLatchTimer?.cancel()
        enterLatchTimer = nil
        if let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivity = nil
        }
        if hidService != 0 {
            IOObjectRelease(hidService)
            hidService = 0
        }
    }

    /// 供 App 内“立即锁屏”按钮显式标记为手动锁屏（开启严格模式时本轮禁止一切自动解锁）
    func markManualLock() {
        pendingAutoLeaveLockAt = nil
        isAutoLeaveCooldown = false
        lastManualLockAt = Date()
        if strictManualLock {
            isManualLockStrictlyBlocked = true
            strictBlockedLoggedInCurrentLock = false
        }
    }

    /// 供“离开自动锁屏”显式标记冷却期（不属于手动锁屏，绝不触发严格手动锁屏拦截）
    func markAutoLeaveLock() {
        pendingAutoLeaveLockAt = Date()
        isAutoLeaveCooldown = true
        isManualLockStrictlyBlocked = false
        strictBlockedLoggedInCurrentLock = false
        lastManualLockAt = Date()
    }

    /// 本次冷却期是否由「离开自动锁屏」触发（用于日志准确区分手动/自动冷却期）
    private(set) var isAutoLeaveCooldown: Bool = false
    private var lastCooldownLogAt: Date = .distantPast

    /// 供“走近自动亮屏解锁”主动唤醒屏幕前调用，抑制合成唤醒事件触发重复验签
    func suppressInputTrigger() {
        lastTriggerAt = Date()
    }

    /// 当前剩余的手动/自动锁屏冷却秒数（无冷却时为 0）
    var remainingCooldownSeconds: TimeInterval {
        guard let lockedAt = lastManualLockAt else { return 0 }
        return max(0, cooldownSeconds - Date().timeIntervalSince(lockedAt))
    }

    private func setupObservers() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenSaverDidStart),
            name: Notification.Name("com.apple.screensaver.didstart"),
            object: nil
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenSaverWillStop),
            name: Notification.Name("com.apple.screensaver.willstop"),
            object: nil
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenSaverDidStop),
            name: Notification.Name("com.apple.screensaver.didstop"),
            object: nil
        )

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(
            self,
            selector: #selector(handleScreenDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc private func handleScreenLocked() {
        DebugTrace.shared.log("SCREEN", "notif_locked")
        updateLockState(true)
    }

    @objc private func handleScreenUnlocked() {
        DebugTrace.shared.log("SCREEN", "notif_unlocked")
        isScreenSaverActive = false
        ScreenSaverSharedState.markStopped()
        updateLockState(false)
        syncHighPrecisionLockMonitoring()
    }

    @objc private func handleScreenSaverDidStart() {
        DebugTrace.shared.log("SCREEN", "saver_did_start")
        isScreenSaverActive = true
        ScreenSaverSharedState.markStarted()
        syncHighPrecisionLockMonitoring()
    }

    @objc private func handleScreenSaverWillStop() {
        DebugTrace.shared.log("SCREEN", "saver_will_stop")
        ScreenSaverSharedState.markWillStop()
        // macOS 27 上屏保退回锁屏密码框时未必立即发 didstop，1.0s 后自动清除屏保活跃标记并同步回收高频监听，避免后续普通锁屏按键仍按屏保等待或在解锁桌面泄漏 2ms 采样器
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            if ScreenSaverSharedState.currentWillStopAt() != nil {
                self.isScreenSaverActive = false
                ScreenSaverSharedState.markStopped()
                self.syncHighPrecisionLockMonitoring()
            }
        }
        // 屏保收到按键/鼠标即将弹出密码框，等 0.45s 密码框就绪后兜底触发解锁（若 pollTick 已先行触发则由 4.5s 防抖跳过，绝不覆盖已采集的键盘/回车唤醒元数据）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            if Self.queryCurrentLockState() {
                self.updateLockState(true)
                self.triggerIfEligible(reason: "screensaver_wake")
            }
        }
    }

    @objc private func handleScreenSaverDidStop() {
        DebugTrace.shared.log("SCREEN", "saver_did_stop")
        isScreenSaverActive = false
        ScreenSaverSharedState.markStopped()
        syncHighPrecisionLockMonitoring()
    }

    @objc private func handleScreenDidWake() {
        DebugTrace.shared.log("SCREEN", "screen_did_wake")
        triggerIfEligible(reason: "screen_wake")
    }

    @objc private func handleSystemDidWake() {
        DebugTrace.shared.log("SCREEN", "system_did_wake")
        triggerIfEligible(reason: "system_wake")
    }

    private func updateLockState(_ locked: Bool) {
        guard locked != isScreenLocked else {
            syncHighPrecisionLockMonitoring()
            return
        }
        isScreenLocked = locked
        if locked {
            let currentIdle = queryHardwareIdleSeconds()
            let isRecentAutoLeaveLock = pendingAutoLeaveLockAt.map { Date().timeIntervalSince($0) <= 15.0 } ?? false
            pendingAutoLeaveLockAt = nil
            if isRecentAutoLeaveLock {
                // 本次由“离开自动锁屏”触发，不进入严格手动锁屏锁定态
                isAutoLeaveCooldown = true
                isManualLockStrictlyBlocked = false
            } else if min(lastUnlockedIdleTime, currentIdle) < 45.0 && !isScreenSaverActive {
                // 锁屏前刚操作过键鼠（< 45 秒，如快捷键 Ctrl+Cmd+Q / 苹果菜单手动锁屏）：启用冷却期；若开启严格手动锁屏则本轮禁止自动解
                isAutoLeaveCooldown = false
                lastManualLockAt = Date()
                if strictManualLock {
                    isManualLockStrictlyBlocked = true
                    strictBlockedLoggedInCurrentLock = false
                }
            }
            previousIdleTime = max(previousIdleTime, currentIdle)
            DebugTrace.shared.log(
                "SCREEN",
                "state_change locked=true autoLeave=\(isRecentAutoLeaveLock) strictBlocked=\(isManualLockStrictlyBlocked) autoLeaveCD=\(isAutoLeaveCooldown) idle=\(String(format: "%.1f", currentIdle))s lastUnlockedIdle=\(String(format: "%.1f", lastUnlockedIdleTime))s"
            )
        } else {
            let prevUnlockedIdle = lastUnlockedIdleTime
            lastManualLockAt = nil
            pendingAutoLeaveLockAt = nil
            isAutoLeaveCooldown = false
            isManualLockStrictlyBlocked = false
            strictBlockedLoggedInCurrentLock = false
            lastUnlockedIdleTime = 0
            previousIdleTime = 0
            DebugTrace.shared.log(
                "SCREEN",
                "state_change locked=false autoLeave=false strictBlocked=\(isManualLockStrictlyBlocked) autoLeaveCD=\(isAutoLeaveCooldown) idle=\(String(format: "%.1f", queryHardwareIdleSeconds()))s lastUnlockedIdle=\(String(format: "%.1f", prevUnlockedIdle))s"
            )
        }
        syncHighPrecisionLockMonitoring()
        onLockStateChanged?(locked)
    }

    /// 仅在锁屏/屏保期间禁用 App Nap 定时器合并、切换 0.02s 高响应轮询并开启 2ms Enter 键采样；解锁回桌面立即降频至 0.40s 并关闭采样
    private func syncHighPrecisionLockMonitoring() {
        let shouldMonitorFast = isScreenLocked || isScreenSaverActive
        if shouldMonitorFast {
            if appNapActivity == nil {
                appNapActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "Owlock lock-screen wake input monitor"
                )
            }
            configurePollTimer(interval: 0.02, tolerance: 0)
            if enterLatchTimer == nil {
                EnterKeyLatch.clear()
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: enterLatchQueue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .milliseconds(0))
                timer.setEventHandler {
                    EnterKeyLatch.sampleNow()
                }
                timer.resume()
                enterLatchTimer = timer
            }
        } else {
            if let timer = enterLatchTimer {
                timer.cancel()
                enterLatchTimer = nil
            }
            EnterKeyLatch.clear()
            if let token = appNapActivity {
                ProcessInfo.processInfo.endActivity(token)
                appNapActivity = nil
            }
            configurePollTimer(interval: 0.40, tolerance: 0.05)
        }
    }

    private func configurePollTimer(interval: TimeInterval, tolerance: TimeInterval) {
        if let timer = pollTimer, timer.isValid, currentPollInterval == interval {
            timer.tolerance = tolerance
            return
        }
        pollTimer?.invalidate()
        currentPollInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollTick()
            }
        }
        timer.tolerance = tolerance
        pollTimer = timer
    }

    private func pollTick() {
        let idle = queryHardwareIdleSeconds()
        let lockedNow = Self.queryCurrentLockState()

        if !lockedNow && !isScreenSaverActive {
            lastUnlockedIdleTime = idle
            if let at = pendingAutoLeaveLockAt {
                let elapsed = Date().timeIntervalSince(at)
                if elapsed > 15.0 || (elapsed >= 2.0 && idle < 1.0) {
                    pendingAutoLeaveLockAt = nil
                }
            }
        }

        if lockedNow != isScreenLocked {
            updateLockState(lockedNow)
        }

        guard lockedNow || isScreenSaverActive else {
            previousIdleTime = idle
            return
        }

        // 在锁屏或屏保状态下，检测到用户静止 >= 0.8s 后按下了任意键盘按键或移动/点击了鼠标：
        // 0 毫秒立即发起蓝牙预验签（与屏保淡出/密码框聚焦动画并行进行，节省近半秒等待）
        if previousIdleTime >= 0.8 && idle < 0.7 {
            let mouseIdle = min(
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved),
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
            )
            if let enterAt = EnterKeyLatch.recentBurstStart(within: 0.90) {
                lastWakeUsedKeyboard = true
                lastWakeUsedEnterKey = true
                lastWakeInputAt = enterAt
                EnterKeyLatch.clear()
            } else {
                // 若刚刚是动鼠标/点鼠标唤醒，密码框内无误输入字符，无需发退格键，直接省 ~180ms
                lastWakeUsedKeyboard = (mouseIdle >= 0.6)
                lastWakeUsedEnterKey = false
                lastWakeInputAt = Date().addingTimeInterval(-min(idle, 0.25))
            }
            let wokeFromSaver = isScreenSaverActive || Self.isScreenSaverWindowOnScreen()
            let reason = wokeFromSaver ? "screensaver_input" : "user_input"
            triggerIfEligible(reason: reason, allowPendingSaverLock: wokeFromSaver)
        }
        previousIdleTime = idle
    }

    private func triggerIfEligible(reason: String, allowPendingSaverLock: Bool = false) {
        let lockedNow = Self.queryCurrentLockState()
        guard lockedNow || allowPendingSaverLock else {
            DebugTrace.shared.logThrottled(
                key: "screen.skip.\(reason).not_locked",
                minInterval: 2.0,
                category: "SCREEN",
                "skip reason=\(reason) why=not_locked"
            )
            return
        }
        if lockedNow && !isScreenLocked {
            updateLockState(true)
        }

        // 严格手动锁屏模式：手动锁屏后本轮完全禁止自动解锁，直至用户手输密码解锁
        if isManualLockStrictlyBlocked {
            DebugTrace.shared.logThrottled(
                key: "screen.skip.\(reason).strict",
                minInterval: 2.0,
                category: "SCREEN",
                "skip reason=\(reason) why=strict"
            )
            if !strictBlockedLoggedInCurrentLock {
                strictBlockedLoggedInCurrentLock = true
                onStrictManualLockBlocked?()
            }
            return
        }

        // 锁屏冷却期检查（1.5 秒日志去重，避免晃动鼠标连打多行重复日志）
        if let lockedAt = lastManualLockAt {
            let elapsed = Date().timeIntervalSince(lockedAt)
            if elapsed < cooldownSeconds {
                let remaining = cooldownSeconds - elapsed
                DebugTrace.shared.logThrottled(
                    key: "screen.skip.\(reason).cooldown",
                    minInterval: 2.0,
                    category: "SCREEN",
                    "skip reason=\(reason) why=cooldown rem=\(String(format: "%.1f", remaining))s"
                )
                let now = Date()
                if now.timeIntervalSince(lastCooldownLogAt) >= 1.5 {
                    lastCooldownLogAt = now
                    onCooldownSkipped?(remaining)
                }
                return
            }
        }

        // 防抖：4.5 秒内不重复发挑战（留足屏保等待 + 首轮输入 + 二轮补输窗口）
        let sinceLastTrigger = Date().timeIntervalSince(lastTriggerAt)
        if sinceLastTrigger < 4.5 {
            DebugTrace.shared.logThrottled(
                key: "screen.skip.\(reason).debounce",
                minInterval: 2.0,
                category: "SCREEN",
                "skip reason=\(reason) why=debounce since=\(String(format: "%.1f", sinceLastTrigger))s"
            )
            return
        }
        lastTriggerAt = Date()
        // 显示器/系统唤醒通知没有键鼠时间戳，若沿用上一次键鼠输入的陈旧时间，解锁引擎会误以为密码框早已就绪而抢输入（导致首轮落空、靠第 2 轮兜底）。
        // 这里以“当前时刻 +0.26s”作参考起点，使首轮至少等待约 0.42s（与深睡唤醒一致）
        if reason == "screen_wake" || reason == "system_wake" {
            lastWakeInputAt = Date().addingTimeInterval(0.26)
            lastWakeUsedKeyboard = false
            lastWakeUsedEnterKey = false
        } else if reason == "screensaver_wake" {
            // 屏保退场兜底唤醒没有精确的键鼠时间戳：仅在未命中 4.5s 防抖（即 pollTick 未先行触发）时回退 0.45s 作为参考起点，绝不覆盖 pollTick 已采集的键盘/回车元数据
            lastWakeInputAt = Date().addingTimeInterval(-0.45)
            lastWakeUsedKeyboard = false
            lastWakeUsedEnterKey = false
        }
        DebugTrace.shared.log(
            "SCREEN",
            "trigger reason=\(reason) kb=\(lastWakeUsedKeyboard) enter=\(lastWakeUsedEnterKey)"
        )
        onWakeAttempt?(reason)
    }

    /// 当前键鼠硬件空闲秒数（用于在自动锁屏前确认用户确实没有正在操作电脑）
    var currentHardwareIdleSeconds: TimeInterval {
        queryHardwareIdleSeconds()
    }

    /// 直接读取内核 IOHIDSystem 的 HIDIdleTime（纳秒 -> 秒），锁屏密码框开启 SecureEventInput 时按键盘也能 100% 感知
    private func queryHardwareIdleSeconds() -> TimeInterval {
        if hidService != 0,
           let prop = IORegistryEntryCreateCFProperty(
               hidService,
               "HIDIdleTime" as CFString,
               kCFAllocatorDefault,
               0
           )?.takeRetainedValue() as? NSNumber {
            return prop.doubleValue / 1_000_000_000.0
        }
        let anyInput = CGEventType(rawValue: ~0) ?? .mouseMoved
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// 直接通过 WindowServer 在屏窗口列表判断屏保画面是否仍在屏幕上显示
    /// （修复 legacyScreenSaver.appex 常驻后台导致 NSWorkspace 进程判断永远为 true 的问题）
    nonisolated static func isScreenSaverWindowOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let saverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let mainArea = max(1.0, Double(mainBounds.width * mainBounds.height))
        for w in list {
            let owner = (w[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            if let bounds = w[kCGWindowBounds as String] as? [String: Any],
               let width = bounds["Width"] as? Double,
               let height = bounds["Height"] as? Double,
               width >= 200, height >= 200 {
                if owner.contains("screensaver") || (layer >= saverLayer && layer < 2_000_000_000 && owner != "loginwindow") {
                    let coverage = (width * height) / mainArea
                    DebugTrace.shared.logThrottled(
                        key: "screen.saver_hit.\(owner)",
                        minInterval: 10.0,
                        category: "SCREEN",
                        "saver_window_hit owner=\(owner) layer=\(layer) size=\(Int(width))x\(Int(height)) cov=\(String(format: "%.2f", coverage))"
                    )
                    return true
                }
            }
        }
        return false
    }

    nonisolated static func queryCurrentLockState() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
