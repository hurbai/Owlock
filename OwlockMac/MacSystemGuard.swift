import Foundation
import AppKit
import CoreAudio
import IOKit
import IOKit.pwr_mgt
@preconcurrency import UserNotifications

// MARK: - Feature 4, 5, 11: 系统守卫（防误锁检测 & 离开暂停媒体）

enum MacSystemGuard {

    /// Feature 4 (看剧/开会防误锁):
    /// 通过 IOKit `IOPMCopyAssertionsByProcess` 检测是否有其他进程（排除 Owlock 自身 PID）
    /// 当前持有阻止屏幕休眠的电源断言（如视频播放器、浏览器全屏播放、Zoom/腾讯会议、屏幕共享等）。
    static func isDisplaySleepPreventedByOtherApps() -> Bool {
        var rawDict: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&rawDict)
        guard status == kIOReturnSuccess,
              let assertionsByPID = rawDict?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return false
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let blockingAssertionTypes: Set<String> = [
            "PreventUserIdleDisplaySleep",
            "NoDisplaySleepAssertion",
            "PreventSystemSleep"
        ]

        for (pidNumber, assertions) in assertionsByPID {
            if pidNumber.int32Value == selfPID {
                continue
            }
            for assertion in assertions {
                guard let assertType = assertion["AssertType"] as? String,
                      blockingAssertionTypes.contains(assertType) else {
                    continue
                }
                if let level = assertion["AssertLevel"] as? NSNumber, level.intValue == 0 {
                    continue
                }
                return true
            }
        }
        return false
    }

    /// Feature 5 (播放声音时防误锁):
    /// 通过 CoreAudio 查询默认音频输出设备是否正在播放声音（零额外权限）。
    static func isAudioOutputActive() -> Bool {
        var defaultDeviceID = AudioObjectID(kAudioObjectUnknown)
        var deviceSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var defaultDeviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let deviceStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultDeviceAddress,
            0,
            nil,
            &deviceSize,
            &defaultDeviceID
        )
        guard deviceStatus == noErr, defaultDeviceID != AudioObjectID(kAudioObjectUnknown) else {
            return false
        }

        var isRunning: UInt32 = 0
        var runningSize = UInt32(MemoryLayout<UInt32>.size)
        var runningAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let runningStatus = AudioObjectGetPropertyData(
            defaultDeviceID,
            &runningAddress,
            0,
            nil,
            &runningSize,
            &isRunning
        )
        guard runningStatus == noErr else {
            return false
        }
        return isRunning != 0
    }

    // MARK: - Feature 11 (离开锁屏自动暂停媒体播放)

    private typealias MRMediaRemoteSendCommandFunc = @convention(c) (UInt32, CFDictionary?) -> Bool

    /// 安全暂停当前正在播放的系统媒体（使用 `kMRPause = 1`，不会误把已暂停的媒体重新播放）。
    /// 若私有框架不可用则静默跳过，绝不崩溃。
    static func pauseMediaPlayback() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY) else {
            return
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "MRMediaRemoteSendCommand") else {
            return
        }
        let sendCommand = unsafeBitCast(sym, to: MRMediaRemoteSendCommandFunc.self)
        let kMRPause: UInt32 = 1
        _ = sendCommand(kMRPause, nil)
    }
}

// MARK: - Feature 22: 权限失效主动系统通知

@MainActor
final class MacPermissionNotifier: NSObject, UNUserNotificationCenterDelegate {

    enum PermissionKind: String, Sendable {
        case accessibility
        case bluetooth
    }

    static let shared = MacPermissionNotifier()

    private static let authRequestedKey = "owlock_notification_auth_requested"
    private nonisolated static let permissionKindUserInfoKey = "owlock_permission_kind"

    private var didSetupDelegate = false
    private var didRequestAuthThisSession = false
    private var lastAccessibilityGranted: Bool?
    private var notifiedAccessibilityDrop = false
    private var notifiedBluetoothUnauthorized = false

    private override init() {
        super.init()
    }

    /// 仅在以 `.app` Bundle 形态运行时访问 `UNUserNotificationCenter.current()`，
    /// 防止命令行/测试/无 Bundle 环境下抛出 NSInternalInconsistencyException 崩溃。
    private static var canUseUserNotifications: Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }
        return Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    /// 初始化通知代理并礼貌请求一次通知权限（可在应用启动时安全调用多次）。
    func setupIfNeeded() {
        guard Self.canUseUserNotifications else { return }
        if !didSetupDelegate {
            didSetupDelegate = true
            UNUserNotificationCenter.current().delegate = self
        }
        requestAuthorizationIfNeeded()
    }

    /// 礼貌地请求一次通知权限（整个安装生命周期仅主动弹窗一次）。
    func requestAuthorizationIfNeeded() {
        guard Self.canUseUserNotifications else { return }
        if !didSetupDelegate {
            didSetupDelegate = true
            UNUserNotificationCenter.current().delegate = self
        }
        guard !didRequestAuthThisSession else { return }
        didRequestAuthThisSession = true

        if UserDefaults.standard.bool(forKey: Self.authRequestedKey) {
            return
        }
        UserDefaults.standard.set(true, forKey: Self.authRequestedKey)

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// 更新辅助功能权限状态：仅当从「已授权 -> 已失效」跌落时发送一次系统通知，恢复授权后重置防骚扰标记。
    func updateAccessibilityStatus(granted: Bool, language: AppLanguage = .system) {
        defer { lastAccessibilityGranted = granted }
        if granted {
            notifiedAccessibilityDrop = false
            return
        }
        if lastAccessibilityGranted == true && !notifiedAccessibilityDrop {
            notifiedAccessibilityDrop = true
            sendNotification(for: .accessibility, language: language)
        }
    }

    /// 更新蓝牙权限状态：仅当进入未授权态时发送一次系统通知，恢复授权后重置防骚扰标记。
    func updateBluetoothStatus(unauthorized: Bool, language: AppLanguage = .system) {
        if !unauthorized {
            notifiedBluetoothUnauthorized = false
            return
        }
        if !notifiedBluetoothUnauthorized {
            notifiedBluetoothUnauthorized = true
            sendNotification(for: .bluetooth, language: language)
        }
    }

    private func clearNotifiedFlag(for kind: PermissionKind) {
        switch kind {
        case .accessibility:
            notifiedAccessibilityDrop = false
        case .bluetooth:
            notifiedBluetoothUnauthorized = false
        }
    }

    /// 打开对应权限的系统设置面板。
    static func openSystemSettings(for kind: PermissionKind) {
        let urlString: String
        switch kind {
        case .accessibility:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .bluetooth:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"
        }
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func sendNotification(for kind: PermissionKind, language: AppLanguage) {
        guard Self.canUseUserNotifications else {
            clearNotifiedFlag(for: kind)
            return
        }
        if !didSetupDelegate {
            didSetupDelegate = true
            UNUserNotificationCenter.current().delegate = self
        }
        didRequestAuthThisSession = true
        UserDefaults.standard.set(true, forKey: Self.authRequestedKey)

        let content = UNMutableNotificationContent()
        switch kind {
        case .accessibility:
            content.title = language.t(
                "Owlock 辅助功能权限已失效",
                "Owlock 輔助使用權限已失效",
                "Owlock Accessibility Permission Revoked"
            )
            content.body = language.t(
                "自动解锁需要辅助功能权限。点击前往「系统设置」重新开启。",
                "自動解鎖需要輔助使用權限。點擊前往「系統設定」重新開啟。",
                "Auto-unlock requires Accessibility permission. Click to reopen it in System Settings."
            )
        case .bluetooth:
            content.title = language.t(
                "Owlock 蓝牙权限未开启",
                "Owlock 藍牙權限未開啟",
                "Owlock Bluetooth Permission Required"
            )
            content.body = language.t(
                "离开锁屏与走近解锁需要蓝牙权限。点击前往「系统设置」授权。",
                "離開鎖屏與走近解鎖需要藍牙權限。點擊前往「系統設定」授權。",
                "Proximity lock & unlock requires Bluetooth permission. Click to authorize in System Settings."
            )
        }
        content.sound = .default
        content.userInfo = [Self.permissionKindUserInfoKey: kind.rawValue]

        let request = UNNotificationRequest(
            identifier: "com.owlock.permission.\(kind.rawValue)",
            content: content,
            trigger: nil
        )
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
                    guard granted, error == nil else {
                        Task { @MainActor [weak self] in
                            self?.clearNotifiedFlag(for: kind)
                        }
                        return
                    }
                    center.add(request) { [weak self] addError in
                        if addError != nil {
                            Task { @MainActor [weak self] in
                                self?.clearNotifiedFlag(for: kind)
                            }
                        }
                    }
                }
            case .authorized, .provisional:
                center.add(request) { [weak self] addError in
                    if addError != nil {
                        Task { @MainActor [weak self] in
                            self?.clearNotifiedFlag(for: kind)
                        }
                    }
                }
            case .denied:
                Task { @MainActor [weak self] in
                    self?.clearNotifiedFlag(for: kind)
                }
            @unknown default:
                Task { @MainActor [weak self] in
                    self?.clearNotifiedFlag(for: kind)
                }
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let kindRaw = response.notification.request.content.userInfo[Self.permissionKindUserInfoKey] as? String
        if let kindRaw, let kind = PermissionKind(rawValue: kindRaw) {
            Task { @MainActor in
                MacPermissionNotifier.openSystemSettings(for: kind)
            }
        }
        completionHandler()
    }
}

// MARK: - Feature 6: 夜间免亮屏时段

enum MacQuietHours {

    /// 判断当前时刻是否处于免亮屏时段 `[startHour, endHour)` 内。
    /// - 支持跨午夜区间（如 `23 -> 7`，命中 23 及 0...6）与同日区间（如 `1 -> 8`，命中 1...7）。
    /// - 当 `startHour == endHour`（归一化到 0..<24 后）时始终返回 `false`。
    static func isInQuietWindow(
        startHour: Int,
        endHour: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        let start = ((startHour % 24) + 24) % 24
        let end = ((endHour % 24) + 24) % 24
        guard start != end else { return false }

        let currentHour = calendar.component(.hour, from: now)
        if start < end {
            return currentHour >= start && currentHour < end
        } else {
            return currentHour >= start || currentHour < end
        }
    }

    /// 将小时数格式化为两位小时字符串（例如 `1` -> `"01:00"`）。
    static func formatHour(_ hour: Int) -> String {
        let normalized = ((hour % 24) + 24) % 24
        return String(format: "%02d:00", normalized)
    }
}

// MARK: - Feature 15: 离开 / 回来触发快捷指令

enum MacShortcutsRunner {

    private static let shortcutsExecutablePath = "/usr/bin/shortcuts"

    /// 异步读取本机可用的「快捷指令」列表，去空白行、按字母排序并在主线程回调。
    /// 若 `/usr/bin/shortcuts` 不可用或执行失败，安全回调空数组。
    static func fetchAvailableShortcuts(completion: @escaping @Sendable ([String]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard FileManager.default.isExecutableFile(atPath: shortcutsExecutablePath) else {
                DispatchQueue.main.async {
                    completion([])
                }
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: shortcutsExecutablePath)
            process.arguments = ["list"]

            let outputPipe = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outputPipe
            process.standardError = FileHandle.nullDevice

            var names: [String] = []
            do {
                try process.run()
                let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0,
                   let output = String(data: data, encoding: .utf8) {
                    names = output
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                }
            } catch {
                names = []
            }

            let sortedNames = names
            DispatchQueue.main.async {
                completion(sortedNames)
            }
        }
    }

    /// 异步触发指定名称的快捷指令（在 `.utility` 后台队列执行，绝不阻塞锁屏/解锁主路径）。
    /// 名称为空或全空白时直接跳过；标准输入/输出/错误均重定向至 `/dev/null` 防止管道阻塞与僵尸进程。
    static func runShortcut(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        DispatchQueue.global(qos: .utility).async {
            guard FileManager.default.isExecutableFile(atPath: shortcutsExecutablePath) else {
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: shortcutsExecutablePath)
            process.arguments = ["run", trimmed]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                // 静默忽略快捷指令启动失败，避免影响主流程
            }
        }
    }
}

// MARK: - Feature 21: 本地离线解锁统计

struct UnlockStats: Codable, Equatable, Sendable {

    private static let storageKey = "owlock_unlock_stats"

    var totalUnlocks: Int
    var firstRoundUnlocks: Int
    var sudoUnlocks: Int
    var autoLocks: Int

    init(
        totalUnlocks: Int = 0,
        firstRoundUnlocks: Int = 0,
        sudoUnlocks: Int = 0,
        autoLocks: Int = 0
    ) {
        self.totalUnlocks = totalUnlocks
        self.firstRoundUnlocks = firstRoundUnlocks
        self.sudoUnlocks = sudoUnlocks
        self.autoLocks = autoLocks
    }

    /// 首轮解锁命中率（0...100 整数百分比；当 `totalUnlocks == 0` 时返回 `0`）。
    var firstRoundHitRate: Int {
        guard totalUnlocks > 0 else { return 0 }
        let clamped = min(max(firstRoundUnlocks, 0), totalUnlocks)
        return Int((Double(clamped) / Double(totalUnlocks) * 100.0).rounded())
    }

    /// 从 `UserDefaults.standard` 读取统计数据，若不存在或解码失败则返回全零初始值。
    static func load() -> UnlockStats {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(UnlockStats.self, from: data) else {
            return UnlockStats()
        }
        return decoded
    }

    /// 将当前统计数据持久化至 `UserDefaults.standard`。
    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
