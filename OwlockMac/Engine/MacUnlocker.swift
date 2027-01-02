import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Carbon
import IOKit
import IOKit.pwr_mgt
import Darwin

enum MacUnlocker {
    static let passwordKeychainAccount = "mac_login_password"

    static func hasSavedPassword() -> Bool {
        KeychainHelper.hasItem(account: passwordKeychainAccount)
    }

    static func savePassword(_ password: String) -> Bool {
        KeychainHelper.saveString(password, account: passwordKeychainAccount)
    }

    static func deletePassword() {
        KeychainHelper.delete(account: passwordKeychainAccount)
    }

    /// 检查辅助功能 / macOS 27 系统与 App 保护覆盖权限
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openAccessibilitySettings() {
        MacPermissionNotifier.openSystemSettings(for: .accessibility)
    }

    private typealias UnlockCompletion = @Sendable (_ unlocked: Bool, _ attempt: Int) -> Void
    private static let inFlightLock = NSLock()
    private static var isUnlockInFlight = false
    private static var pendingCompletions: [UnlockCompletion] = []

    private static func finishUnlockAttempt(unlocked: Bool, attempt: Int) {
        inFlightLock.lock()
        let callbacks = pendingCompletions
        pendingCompletions.removeAll()
        isUnlockInFlight = false
        inFlightLock.unlock()

        for callback in callbacks {
            callback(unlocked, attempt)
        }
    }

    /// 双引擎解锁：
    /// - 第 1 轮（主攻 · 方案 A）：AXSecureTextField 焦点探测 + 帧同步自适应极速输入（不丢首字、低刷屏防吞字）
    /// - 第 2 轮（兜底 · 稳态方案）：若首轮未解开，自动跨过 PAM 冷却窗口并清框重输兜底
    static func wakeAndUnlock(
        fromScreenSaver: Bool = false,
        usedKeyboardToWake: Bool = true,
        usedEnterKeyToWake: Bool = false,
        wakeInputAt: Date? = nil,
        programmaticWake: Bool = false,
        completion: (@Sendable (_ unlocked: Bool, _ attempt: Int) -> Void)? = nil
    ) -> Bool {
        inFlightLock.lock()
        if isUnlockInFlight {
            if let completion {
                pendingCompletions.append(completion)
            }
            inFlightLock.unlock()
            return true
        }
        inFlightLock.unlock()

        // 仅同步检查钥匙串条目是否存在（不解密 kSecReturnData，保留 Bool 返回语义且绝不在主线程阻塞钥匙串读取）
        guard hasSavedPassword() else {
            completion?(false, 0)
            return false
        }

        inFlightLock.lock()
        if isUnlockInFlight {
            if let completion {
                pendingCompletions.append(completion)
            }
            inFlightLock.unlock()
            return true
        }
        isUnlockInFlight = true
        if let completion {
            pendingCompletions.append(completion)
        }
        inFlightLock.unlock()

        let initialWakeRef = wakeInputAt ?? Date()

        DispatchQueue.global(qos: .userInteractive).async {
            let traceStart = Date()
            // 将 KeychainHelper.loadData 移至高优先级后台队列执行，避免锁屏时阻塞 @MainActor，
            // 并在退出作用域时通过 memset_s 立即清零原始密码字节缓冲
            guard var passwordData = KeychainHelper.loadData(account: passwordKeychainAccount),
                  !passwordData.isEmpty else {
                DebugTrace.shared.log("UNLOCK", "abort reason=keychain_load_failed")
                finishUnlockAttempt(unlocked: false, attempt: 0)
                return
            }
            defer {
                zeroData(&passwordData)
            }
            guard let password = String(data: passwordData, encoding: .utf8), !password.isEmpty else {
                DebugTrace.shared.log("UNLOCK", "abort reason=keychain_decode_failed")
                finishUnlockAttempt(unlocked: false, attempt: 0)
                return
            }

            let displayAsleep = anyOnlineDisplayAsleep()
            DebugTrace.shared.log(
                "UNLOCK",
                "start fromSaver=\(fromScreenSaver) displayAsleep=\(displayAsleep) kb=\(usedKeyboardToWake) enter=\(usedEnterKeyToWake) prog=\(programmaticWake)"
            )
            declareUserActivity()
            var referenceStart = initialWakeRef

            // 若为“走近自动亮屏解锁”（用户未碰键鼠），主动发送无害唤醒脉冲以打断屏保并唤出/聚焦系统密码框
            if programmaticWake {
                if displayAsleep {
                    usleep(150_000)
                }
                postWakeNudge()
                referenceStart = Date()
            }

            // 0. 若屏保刚被打断，最多等 0.85s 确认系统确实进入了锁屏态（若系统未设锁屏密码直接进了桌面，安全退出绝不乱输）
            guard waitForScreenLockedState(maxWait: 0.85) else {
                DebugTrace.shared.log("UNLOCK", "exit_already_unlocked elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms")
                finishUnlockAttempt(unlocked: true, attempt: 0)
                return
            }

            // 1. 探测锁屏密码框聚焦就绪（优先 AXSecureTextField 精准识别，辅以外接屏真亮屏检测 + SecureEventInput）
            waitForPasswordFieldReady(
                since: referenceStart,
                fromScreenSaver: fromScreenSaver,
                displayAsleep: displayAsleep,
                usedKeyboardToWake: usedKeyboardToWake && !programmaticWake,
                usedEnterKeyToWake: usedEnterKeyToWake && !programmaticWake,
                programmaticWake: programmaticWake
            )
            DebugTrace.shared.log(
                "UNLOCK",
                "field_ready elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms axFocused=\(isAXSecurePasswordFieldFocused()) secureInput=\(IsSecureEventInputEnabled()) displaysAwake=\(areAllOnlineDisplaysAwake())"
            )

            guard isScreenStillLocked() else {
                DebugTrace.shared.log("UNLOCK", "exit_unlocked_before_entry elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms")
                finishUnlockAttempt(unlocked: true, attempt: 0)
                return
            }

            // 2. 仅在物理键盘唤醒时等手指抬起（鼠标唤醒与走近无感唤醒直接零等待进入输入）
            if usedKeyboardToWake && !programmaticWake {
                waitForPhysicalKeyRelease(maxWait: 0.25)
            }

            let existingLen = focusedSecureFieldLength()

            // 3. 第 1 轮主攻：匹配显示器帧率周期零丢字极速输入（若 AX 已确认框内为 0 字则跳过退格，立省 ~90ms）
            let backspaces: Int
            if programmaticWake {
                backspaces = 0
            } else if let len = existingLen {
                backspaces = (len == 0) ? 0 : min(max(len + 1, 2), 32)
            } else {
                backspaces = usedKeyboardToWake ? 3 : 0
            }
            let round1Submitted = performFrameSyncedPasswordEntry(
                password,
                backspaces: backspaces,
                holdUs: 3_800,
                gapUs: 14_700
            )
            if !round1Submitted {
                DebugTrace.shared.log(
                    "UNLOCK",
                    "round1_aborted_already_unlocked elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms"
                )
                finishUnlockAttempt(unlocked: !isScreenStillLocked(), attempt: 0)
                return
            }
            DebugTrace.shared.log(
                "UNLOCK",
                "round1_submitted elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms"
            )

            // 4. 首轮提交窗口（基础 0.85s + 转菊花按需顺延 0.70s；解开即按 40ms 轮询立刻返回，不拖慢 M 芯片极速路径）
            if waitUntilUnlocked(maxWait: 0.85, spinnerGrace: 0.70) {
                DebugTrace.shared.log("UNLOCK", "round1_ok elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms")
                if programmaticWake {
                    declareUserActivity()
                }
                finishUnlockAttempt(unlocked: true, attempt: 1)
                return
            }
            DebugTrace.shared.log(
                "UNLOCK",
                "round1_miss elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms axFocused=\(isAXSecurePasswordFieldFocused()) spinner=\(isAXLockScreenSpinnerVisible()) secureInput=\(IsSecureEventInputEnabled())"
            )

            // 5. 第 2 轮兜底：清框重输
            // 若来自屏保/物理键盘唤醒且首轮落空（常见于系统安全输入屏蔽物理 Enter 检测，触发 macOS 约 2.2s 空密码 PAM 冷却），
            // 确保在第 2 轮开输前跨过 2.35s 冷却窗口（且等待进度菊花消失），彻底避免第 2 轮再次撞进 PAM 黑洞
            if (fromScreenSaver || usedKeyboardToWake) && !programmaticWake {
                let minRound2Start: TimeInterval = 2.35
                let maxRound2Wait: TimeInterval = 2.85
                while Date().timeIntervalSince(referenceStart) < maxRound2Wait {
                    if !isScreenStillLocked() {
                        finishUnlockAttempt(unlocked: true, attempt: 1)
                        return
                    }
                    let sinceRef = Date().timeIntervalSince(referenceStart)
                    if sinceRef >= minRound2Start && !isAXLockScreenSpinnerVisible() {
                        break
                    }
                    usleep(20_000)
                }
                if !isScreenStillLocked() {
                    finishUnlockAttempt(unlocked: true, attempt: 1)
                    return
                }
            } else if isAXLockScreenSpinnerVisible() {
                // 走近唤醒或鼠标唤醒若此时 PAM 仍在转菊花，先等菊花消散（最长 1.2s），避免在校验未完成时抢输清框
                let spinnerWaitEnd = Date().addingTimeInterval(1.20)
                while Date() < spinnerWaitEnd && isAXLockScreenSpinnerVisible() {
                    if !isScreenStillLocked() {
                        if programmaticWake {
                            declareUserActivity()
                        }
                        finishUnlockAttempt(unlocked: true, attempt: 1)
                        return
                    }
                    usleep(25_000)
                }
                if !isScreenStillLocked() {
                    if programmaticWake {
                        declareUserActivity()
                    }
                    finishUnlockAttempt(unlocked: true, attempt: 1)
                    return
                }
            }

            declareUserActivity()
            let needRound2WakeFocus = programmaticWake
                || (!isAXSecurePasswordFieldFocused() && !IsSecureEventInputEnabled())
            if needRound2WakeFocus {
                postWakeNudge()
                // 次轮兜底前主动确认密码框获焦或安全输入就绪（最长 1.20s，每 20ms 轮询获焦即刻开输），
                // 避免屏保过渡期或 Intel 刚醒未获焦时盲输落空
                let focusStart = Date()
                while Date().timeIntervalSince(focusStart) < 1.20 {
                    if !isScreenStillLocked() {
                        if programmaticWake {
                            declareUserActivity()
                        }
                        finishUnlockAttempt(unlocked: true, attempt: 1)
                        return
                    }
                    let waited = Date().timeIntervalSince(focusStart)
                    if isAXSecurePasswordFieldFocused() && waited >= 0.08 {
                        break
                    }
                    if waited >= 0.30 && IsSecureEventInputEnabled() {
                        break
                    }
                    usleep(20_000)
                }
                DebugTrace.shared.log(
                    "UNLOCK",
                    "round2_focus_ready waited=\(Int(Date().timeIntervalSince(focusStart) * 1000))ms axFocused=\(isAXSecurePasswordFieldFocused()) secureInput=\(IsSecureEventInputEnabled()) prog=\(programmaticWake)"
                )
                usleep(80_000)
            } else {
                usleep(100_000)
            }

            let round2ExistingLen = focusedSecureFieldLength()
            let round2MaxBackspaces = max(64, password.count + 4)
            let round2Backspaces = min(max(max(round2ExistingLen ?? 0, password.count) + 2, 8), round2MaxBackspaces)
            let round2Submitted = performFrameSyncedPasswordEntry(
                password,
                backspaces: round2Backspaces,
                holdUs: 5_000,
                gapUs: 18_000
            )
            if !round2Submitted {
                DebugTrace.shared.log(
                    "UNLOCK",
                    "round2_aborted_already_unlocked elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms"
                )
                finishUnlockAttempt(unlocked: !isScreenStillLocked(), attempt: 1)
                return
            }

            let unlocked = waitUntilUnlocked(maxWait: 1.20, spinnerGrace: 0.60)
            DebugTrace.shared.log(
                "UNLOCK",
                "round2_result unlocked=\(unlocked) elapsed=\(Int(Date().timeIntervalSince(traceStart) * 1000))ms axFocused=\(isAXSecurePasswordFieldFocused()) spinner=\(isAXLockScreenSpinnerVisible())"
            )
            if unlocked && programmaticWake {
                declareUserActivity()
            }
            finishUnlockAttempt(unlocked: unlocked, attempt: 2)
        }
        return true
    }

    /// 轮询等待屏幕解锁（每 40ms 检查一次），解开即返回 true；
    /// 若达上限时锁屏密码框旁仍在转 PAM 校验菊花，按需额外顺延 spinnerGrace 等其出结果，避免误判或打断即将成功的验证
    private static func waitUntilUnlocked(maxWait: TimeInterval, spinnerGrace: TimeInterval = 0) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < maxWait {
            usleep(40_000)
            if !isScreenStillLocked() { return true }
        }
        if spinnerGrace > 0 && isAXLockScreenSpinnerVisible() {
            let graceEnd = Date().addingTimeInterval(spinnerGrace)
            while Date() < graceEnd {
                usleep(40_000)
                if !isScreenStillLocked() { return true }
                if !isAXLockScreenSpinnerVisible() {
                    let settleEnd = Date().addingTimeInterval(0.12)
                    while Date() < settleEnd {
                        usleep(30_000)
                        if !isScreenStillLocked() { return true }
                    }
                    break
                }
            }
        }
        return !isScreenStillLocked()
    }

    private static func waitForScreenLockedState(maxWait: TimeInterval) -> Bool {
        if isScreenStillLocked() { return true }
        let start = Date()
        while Date().timeIntervalSince(start) < maxWait {
            usleep(25_000)
            if isScreenStillLocked() { return true }
        }
        return isScreenStillLocked()
    }

    /// 优先通过辅助功能探测 AXSecureTextField 焦点；
    /// 若来自屏保唤醒，则锚定系统 `com.apple.screensaver.willstop`（屏保真正开始退场的时刻）起算 0.90s，
    /// 彻底解决「慢移鼠标导致首像素计时抢输」以及「macOS 27 锁屏态不发 didstop 导致死等 2 秒」的问题
    private static func waitForPasswordFieldReady(
        since referenceStart: Date,
        fromScreenSaver: Bool,
        displayAsleep: Bool,
        usedKeyboardToWake: Bool,
        usedEnterKeyToWake: Bool,
        programmaticWake: Bool
    ) {
        let loopStart = Date()
        let initialSecure = IsSecureEventInputEnabled()

        if fromScreenSaver && !displayAsleep {
            // macOS /etc/pam.d/screensaver 配置了 `pam_opendirectory.so nullok`：
            // 当用户按物理 Enter 键唤醒屏保时，loginwindow 会将空串 "" 提交给 PAM，触发 OpenPAM 约 2.0~2.2s 的失败延迟；
            // 在此期间密码框虽允许敲入圆点，但会忽略回车并在空密码失败回调到达时抖动。
            // 因此在检测到物理 Enter 唤醒（含等框期间持续复查 Enter 锁存器，或 AX 树出现进度菊花）时等待至 2.30s 再一次性填入即解；
            // 其他按键 / 鼠标维持提前就绪探测（0.48s 连续两次确认聚焦即开输）。
            var enterWakeMode = usedEnterKeyToWake
            let maxSaverWait: TimeInterval = 2.85
            var sentAssistNudge = programmaticWake
            var consecutiveAXReady = 0

            while Date().timeIntervalSince(loopStart) < maxSaverWait {
                let now = Date()
                let willStopAt = MacScreenMonitor.saverWillStopTimestamp()
                let sinceRef = now.timeIntervalSince(referenceStart)

                // 持续复查 Enter 锁存器：即使唤醒瞬间 HIDIdleTime 领先于 keyState 更新，等框期间也能实时补捕快速点按的 Enter
                if !enterWakeMode && !programmaticWake && MacScreenMonitor.hadRecentPhysicalEnterKey(within: 0.90) {
                    enterWakeMode = true
                    consecutiveAXReady = 0
                }

                // 若用户仅轻微碰了 1~2 像素鼠标导致 0.25s 后系统仍未发出 screensaver.willstop，补发一次唤醒脉冲确保屏保退出
                if !usedKeyboardToWake && willStopAt == nil && !sentAssistNudge && now.timeIntervalSince(loopStart) >= 0.25 {
                    sentAssistNudge = true
                    postWakeNudge()
                }

                // 二重兜底：若系统密码框旁正显示 PAM 校验进度菊花（AXProgressIndicator），自动切入空密码等待态
                if !enterWakeMode && usedKeyboardToWake && sinceRef >= 0.45 && isAXLockScreenSpinnerVisible() {
                    enterWakeMode = true
                }

                // 屏保提前就绪探测：非 Enter 唤醒时，若 >= 0.48s 且连续两次（间隔 15ms）确认 AXSecureTextField 聚焦就绪，立刻提前开输
                if !enterWakeMode && sinceRef >= 0.48 && IsSecureEventInputEnabled() {
                    if isAXSecurePasswordFieldFocused() {
                        consecutiveAXReady += 1
                        if consecutiveAXReady >= 2 {
                            return
                        }
                    } else {
                        consecutiveAXReady = 0
                    }
                }

                let targetAfterWillStop: TimeInterval = enterWakeMode ? 2.20 : 0.90
                let targetFallback: TimeInterval = enterWakeMode ? 2.30 : 1.02
                let readyByWillStop = willStopAt.map { now.timeIntervalSince($0) >= targetAfterWillStop } ?? false
                let readyByFallback = (willStopAt == nil && sinceRef >= targetFallback)

                if (readyByWillStop || readyByFallback) && IsSecureEventInputEnabled() {
                    if enterWakeMode && isAXLockScreenSpinnerVisible() && Date().timeIntervalSince(loopStart) < 2.65 {
                        usleep(20_000)
                        continue
                    }
                    return
                }
                usleep(15_000)
            }
            return
        }

        // 非屏保但屏幕已点亮的锁屏界面按物理 Enter，同样会触发空密码 PAM 校验延迟（约 2.0~2.2s）
        let lateEnterNow = !usedEnterKeyToWake && !programmaticWake && !displayAsleep && MacScreenMonitor.hadRecentPhysicalEnterKey(within: 0.90)
        if (usedEnterKeyToWake || lateEnterNow || (usedKeyboardToWake && isAXLockScreenSpinnerVisible())) && !displayAsleep {
            let targetEnterWait: TimeInterval = 2.25
            let maxEnterWait: TimeInterval = 2.70
            while Date().timeIntervalSince(loopStart) < maxEnterWait {
                if Date().timeIntervalSince(referenceStart) >= targetEnterWait && IsSecureEventInputEnabled() {
                    if isAXLockScreenSpinnerVisible() && Date().timeIntervalSince(loopStart) < 2.55 {
                        usleep(20_000)
                        continue
                    }
                    return
                }
                usleep(15_000)
            }
            return
        }

        // 功能 2：外接屏深度休眠真亮屏检测
        // 外接 DP / HDMI / USB-C 显示器从深度休眠唤醒常需 0.6~1.8s 链路握手：
        // 等到所有在线显示器 CGDisplayIsAsleep == 0，确认 AX 聚焦后留 0.18s（未见 AX 聚焦则留 0.30s）即可开输
        if displayAsleep {
            var displayAwokeAt: Date? = areAllOnlineDisplaysAwake() ? Date() : nil
            var assistNudgesSent = 0
            let maxDeepWakeWait: TimeInterval = 2.40

            while Date().timeIntervalSince(loopStart) < maxDeepWakeWait {
                let now = Date()
                if displayAwokeAt == nil {
                    if areAllOnlineDisplaysAwake() {
                        displayAwokeAt = now
                    } else if programmaticWake {
                        let elapsed = now.timeIntervalSince(loopStart)
                        if (assistNudgesSent == 0 && elapsed >= 0.45)
                            || (assistNudgesSent == 1 && elapsed >= 0.95) {
                            // 刚锁屏熄屏过渡期或外接 DP 首次信号未唤醒时，分别在 0.45s / 0.95s 补发唤醒脉冲
                            assistNudgesSent += 1
                            declareUserActivity()
                            postWakeNudge()
                        }
                    }
                }

                if let awokeAt = displayAwokeAt {
                    let sinceAwoke = now.timeIntervalSince(awokeAt)
                    let axFocused = isAXSecurePasswordFieldFocused()
                    if (axFocused && sinceAwoke >= 0.18) || (sinceAwoke >= 0.38 && IsSecureEventInputEnabled()) {
                        return
                    }
                }
                usleep(15_000)
            }
            return
        }

        // 非屏保且屏幕原本已亮起
        let baseWake: TimeInterval = usedKeyboardToWake ? 0.26 : 0.16
        let maxLoopWait: TimeInterval = 0.65

        while Date().timeIntervalSince(loopStart) < maxLoopWait {
            // 若在 0~220ms 亮屏等待期内补捕到物理 Enter，立即切入 2.25s 空密码 PAM 等待
            if !programmaticWake && MacScreenMonitor.hadRecentPhysicalEnterKey(within: 0.90) {
                let targetEnterWait: TimeInterval = 2.25
                let maxEnterWait: TimeInterval = 2.70
                while Date().timeIntervalSince(loopStart) < maxEnterWait {
                    if Date().timeIntervalSince(referenceStart) >= targetEnterWait && IsSecureEventInputEnabled() {
                        return
                    }
                    usleep(15_000)
                }
                return
            }

            if isAXSecurePasswordFieldFocused() && (!usedKeyboardToWake || Date().timeIntervalSince(referenceStart) >= 0.22) {
                usleep(30_000)
                return
            }

            let sinceWake = Date().timeIntervalSince(referenceStart)
            let secureNow = IsSecureEventInputEnabled()
            if secureNow && sinceWake >= baseWake {
                if !initialSecure {
                    usleep(70_000)
                }
                return
            }
            usleep(15_000)
        }
    }

    /// 检测是否存在任意在线显示器处于休眠态（覆盖外接 DP / HDMI / USB-C 屏幕）
    private static func anyOnlineDisplayAsleep() -> Bool {
        !areAllOnlineDisplaysAwake()
    }

    /// 确认所有在线非镜像显示器均已真正亮屏（CGDisplayIsAsleep == 0）
    private static func areAllOnlineDisplaysAwake() -> Bool {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &displayCount) == .success, displayCount > 0 else {
            return CGDisplayIsAsleep(CGMainDisplayID()) == 0
        }
        for i in 0..<Int(displayCount) {
            let id = displayIDs[i]
            if CGDisplayIsAsleep(id) != 0 {
                return false
            }
        }
        return true
    }

    /// 安全地将 CoreFoundation 返回值转为 `AXUIElement`（先校验 `CFGetTypeID`，避免异常类型导致强转崩溃）
    private static func asAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    /// 探测锁屏密码框所在容器内是否正在显示 PAM 认证进度菊花（AXProgressIndicator）
    private static func isAXLockScreenSpinnerVisible() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              var root = asAXUIElement(focusedRef) else {
            return false
        }
        for _ in 0..<3 {
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(root, kAXParentAttribute as CFString, &parentRef) == .success,
               let parent = asAXUIElement(parentRef) {
                root = parent
            } else {
                break
            }
        }
        var visited = 0
        func containsSpinner(_ el: AXUIElement, depth: Int) -> Bool {
            guard depth <= 3, visited < 40 else { return false }
            visited += 1
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String,
               role == (kAXProgressIndicatorRole as String) {
                return true
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AnyObject] {
                for childRef in children {
                    if let child = asAXUIElement(childRef), containsSpinner(child, depth: depth + 1) {
                        return true
                    }
                }
            }
            return false
        }
        return containsSpinner(root, depth: 0)
    }

    /// 仅读取当前锁屏焦点密码框的已输入字符数（绝不读取或记录密码内容）
    private static func focusedSecureFieldLength() -> Int? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let element = asAXUIElement(focusedRef) else {
            return nil
        }
        var subroleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
              let subrole = subroleRef as? String,
              subrole == (kAXSecureTextFieldSubrole as String) else {
            return nil
        }
        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef) == .success,
              let value = valRef as? String else {
            return nil
        }
        return value.count
    }

    /// 通过 macOS 辅助功能 API 探测当前系统焦点是否已经是密码输入框 (AXSecureTextField)
    private static func isAXSecurePasswordFieldFocused() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard err == .success, let element = asAXUIElement(focusedRef) else {
            return false
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        return false
    }

    /// 等待用户手指松开物理按键（HIDIdleTime >= 0.10s），避免物理按键与自动输入重叠
    private static func waitForPhysicalKeyRelease(maxWait: TimeInterval) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        let start = Date()
        while Date().timeIntervalSince(start) < maxWait {
            if let prop = IORegistryEntryCreateCFProperty(
                service,
                "HIDIdleTime" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? NSNumber {
                let idleSec = prop.doubleValue / 1_000_000_000.0
                if idleSec >= 0.10 {
                    return
                }
            } else {
                return
            }
            usleep(18_000)
        }
    }

    private static func isScreenStillLocked() -> Bool {
        MacScreenMonitor.queryCurrentLockState()
    }

    /// Feature 13: 执行用户选择的离开动作（仅锁屏 / 锁屏并立刻熄屏 / 启动屏保）
    static func performLeaveAction(_ action: LeaveAction) {
        switch action {
        case .lockOnly:
            lockScreenNow()

        case .lockAndSleepDisplay:
            lockScreenNow()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
                sleepDisplayNow()
            }

        case .startScreenSaver:
            startScreenSaverNow()
        }
    }

    /// 立刻锁定屏幕
    static func lockScreenNow() {
        if let libHandle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY) {
            defer { dlclose(libHandle) }
            if let sym = dlsym(libHandle, "SACLockScreenImmediate") {
                typealias LockFunc = @convention(c) () -> Void
                let lockFunc = unsafeBitCast(sym, to: LockFunc.self)
                lockFunc()
                return
            }
        }
        sleepDisplayNow()
    }

    private static func sleepDisplayNow() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    private static func startScreenSaverNow() {
        let saverURL = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")
        if FileManager.default.fileExists(atPath: saverURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: saverURL, configuration: config) { _, error in
                if error != nil {
                    fallbackLaunchScreenSaverOrLock()
                }
            }
        } else {
            fallbackLaunchScreenSaverOrLock()
        }
    }

    /// 在后台线程执行 `/usr/bin/open -a ScreenSaverEngine`，避免在主线程或 `NSWorkspace.openApplication` 回调内阻塞 `waitUntilExit()`。
    private static func fallbackLaunchScreenSaverOrLock() {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let status = try SubprocessRunner.runQuiet("/usr/bin/open", arguments: ["-a", "ScreenSaverEngine"])
                if status != 0 {
                    lockScreenNow()
                }
            } catch {
                lockScreenNow()
            }
        }
    }

    private static let userActivityLock = NSLock()
    private static var userActivityAssertionID: IOPMAssertionID = 0

    /// 向 powerd 声明用户活跃：复用同一 assertionID 由系统按正常息屏时间自动到期，
    /// 绝不提前调用 IOPMAssertionRelease（提前释放会立刻触发 WindowServer 10 秒 Dim→Sleep 倒计时并把刚解开的屏幕重新锁上）
    private static func declareUserActivity() {
        userActivityLock.lock()
        defer { userActivityLock.unlock() }
        _ = IOPMAssertionDeclareUserActivity(
            "Owlock Unlock" as CFString,
            kIOPMUserActiveLocal,
            &userActivityAssertionID
        )
    }

    /// 发送零字符副作用的轻微鼠标位移 + Shift 脉冲，用于无键鼠接触时打断屏保并唤出锁屏密码输入框
    private static func postWakeNudge() {
        let source = CGEventSource(stateID: .privateState)
        let pos = CGEvent(source: nil)?.location ?? CGPoint(x: 500, y: 500)
        if let moveOut = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: CGPoint(x: pos.x + 6, y: pos.y),
            mouseButton: .left
        ),
           let moveBack = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: pos,
            mouseButton: .left
        ) {
            moveOut.setIntegerValueField(.mouseEventDeltaX, value: 6)
            moveBack.setIntegerValueField(.mouseEventDeltaX, value: -6)
            moveOut.post(tap: .cghidEventTap)
            usleep(10_000)
            moveBack.post(tap: .cghidEventTap)
            usleep(10_000)
        }

        if let shiftDown = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: true),
           let shiftUp = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: false) {
            shiftDown.flags = .maskShift
            shiftUp.flags = []
            shiftDown.post(tap: .cghidEventTap)
            usleep(8_000)
            shiftUp.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }

    // MARK: - 自适应帧同步零丢字输入引擎（自动匹配显示器刷新率，30Hz/50Hz 低刷屏自动拉宽单键间隔防止同帧合并吞字）

    /// 读取所有在线非镜像显示器的最低正刷新率；>= 60Hz 或无法读取时按 60Hz 处理
    private static func minimumOnlineDisplayRefreshRateHz() -> Double {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &displayCount) == .success, displayCount > 0 else {
            return 60.0
        }
        var minHz: Double = 60.0
        for i in 0..<Int(displayCount) {
            let id = displayIDs[i]
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { continue }
            if let mode = CGDisplayCopyDisplayMode(id) {
                let hz = mode.refreshRate
                if hz > 1.0 && hz < minHz {
                    minHz = hz
                }
            }
        }
        return max(24.0, minHz)
    }

    /// 仅当「桌面已不再锁屏」且「系统安全密码输入框也已退出」双重成立时才中止输入：
    /// - 若用户中途用 Touch ID / Apple Watch 抢先解锁，立即停止敲字防止剩余密码落入聊天框或终端；
    /// - 若仅处于锁屏/屏保过渡帧（安全输入仍激活或锁屏标志仍为 true），绝不误掐断正常解锁。
    private static func shouldAbortPasswordEntryForUnlockedDesktop() -> Bool {
        !isScreenStillLocked() && !IsSecureEventInputEnabled()
    }

    private static func zeroData(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
    }

    @discardableResult
    private static func performFrameSyncedPasswordEntry(
        _ password: String,
        backspaces: Int,
        holdUs: useconds_t,
        gapUs: useconds_t
    ) -> Bool {
        let minHz = minimumOnlineDisplayRefreshRateHz()
        let effectiveGapUs: useconds_t
        if minHz < 59.0 {
            // 低刷屏（如 30Hz 4K HDMI / 50Hz）：确保单键总周期 >= 单帧时长 + 2.5ms 裕量
            let requiredCycleUs = useconds_t(ceil(1_000_000.0 / minHz)) + 2_500
            let adaptiveGap = requiredCycleUs > holdUs ? (requiredCycleUs - holdUs) : gapUs
            effectiveGapUs = max(gapUs, adaptiveGap)
        } else {
            effectiveGapUs = gapUs
        }

        let source = CGEventSource(stateID: .privateState)

        if shouldAbortPasswordEntryForUnlockedDesktop() {
            return false
        }

        // 1. 按需清空唤醒按键（鼠标唤醒或框为空时 backspaces=0 直接跳过）
        if backspaces > 0 {
            for _ in 0..<backspaces {
                if shouldAbortPasswordEntryForUnlockedDesktop() {
                    return false
                }
                postKey(keyCode: 51, source: source, holdUs: holdUs)
                usleep(effectiveGapUs)
            }
            usleep(25_000)
        }

        // 2. 按完整 Unicode 标量逐字符输入（兼容 BMP 单码元与 Emoji/代理对双码元），每字前复查是否已解锁防密码落入桌面
        for scalar in password.unicodeScalars {
            if shouldAbortPasswordEntryForUnlockedDesktop() {
                return false
            }
            var units = Array(scalar.utf16)
            guard !units.isEmpty,
                  let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                continue
            }
            keyDown.flags = []
            keyUp.flags = []
            keyDown.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            keyUp.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            keyDown.post(tap: .cghidEventTap)
            usleep(holdUs)
            keyUp.post(tap: .cghidEventTap)
            usleep(effectiveGapUs)
        }

        usleep(max(20_000, effectiveGapUs))
        if shouldAbortPasswordEntryForUnlockedDesktop() {
            return false
        }
        postKey(keyCode: 36, source: source, holdUs: holdUs)
        return true
    }

    private static func postKey(keyCode: CGKeyCode, source: CGEventSource?, holdUs: useconds_t = 4_000) {
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = []
        keyUp.flags = []
        keyDown.post(tap: .cghidEventTap)
        usleep(holdUs)
        keyUp.post(tap: .cghidEventTap)
    }
}
