import Foundation
import AppKit
@preconcurrency import UserNotifications

// MARK: - Feature 22: 权限失效主动系统通知

@MainActor
final class MacPermissionNotifier: NSObject, UNUserNotificationCenterDelegate {

    enum PermissionKind: String, Sendable {
        case accessibility
        case bluetooth
    }

    static let shared = MacPermissionNotifier()

    private static let authRequestedKey = OwlockDefaults.Key.notificationAuthRequested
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
    private func requestAuthorizationIfNeeded() {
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
            content.title = language.s("leave.owlock_accessibility_permission_revoked")
            content.body = language.s("leave.auto_unlock_requires_accessibility_permission")
        case .bluetooth:
            content.title = language.s("leave.owlock_bluetooth_permission_required")
            content.body = language.s("leave.proximity_lock_unlock_requires_bluetooth")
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
