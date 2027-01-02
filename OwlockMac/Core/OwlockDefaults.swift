import Foundation

/// Owlock 全应用用户偏好与出厂默认值单一真相来源（Single Source of Truth）。
/// 修改任意默认值或存储键时，只需维护此文件，避免在控制器、设置页、更新器中散落硬编码。
enum OwlockDefaults {

    // MARK: - UserDefaults Keys

    enum Key {
        // 通用与界面
        static let appLanguage = "owlock_app_language"
        static let appAppearance = "owlock_app_appearance"
        static let debugTraceEnabled = "owlock_debug_trace_enabled"

        // 解锁与锁屏策略
        static let unlockEnabled = "owlock_enabled"
        static let unlockOnApproach = "owlock_unlock_on_approach"
        static let unlockOnInput = "owlock_unlock_on_input"
        static let unlockRssiThreshold = "owlock_rssi_threshold"
        static let manualLockCooldown = "owlock_cooldown"
        static let strictManualLock = "owlock_strict_manual_lock"
        static let autoLockOnLeave = "owlock_auto_lock"
        static let lockRssiThreshold = "owlock_lock_rssi"
        static let autoLockDelay = "owlock_auto_lock_delay"

        // 智能锁屏与快捷指令
        static let preventLockOnDisplayAssertion = "owlock_prevent_lock_display_assertion"
        static let preventLockOnAudioPlayback = "owlock_prevent_lock_audio"
        static let pauseMediaOnLeaveLock = "owlock_pause_media_on_lock"
        static let leaveAction = "owlock_leave_action"
        static let quietHoursEnabled = "owlock_quiet_hours_enabled"
        static let quietStartHour = "owlock_quiet_start_hour"
        static let quietEndHour = "owlock_quiet_end_hour"
        static let leaveShortcut = "owlock_leave_shortcut"
        static let returnShortcut = "owlock_return_shortcut"

        // 设备与蓝牙钥匙
        static let singleDevice = "owlock_single_device"
        static let singleDevices = "owlock_single_devices"
        static let singleDeviceAliases = "owlock_single_device_aliases"

        // 安全、钥匙串与多机协作
        static let sudoUnlockEnabled = "owlock_sudo_enabled"
        static let lanConflictDetectionEnabled = "owlock_lan_conflict_enabled"
        static let lanSignalRelayEnabled = "owlock_lan_relay_enabled"
        static let lanInstanceId = "owlock_lan_instance_id"
        static let keychainWarmedCDHash = "owlock_keychain_warmed_cdhash"

        // 通知与本地统计
        static let notificationAuthRequested = "owlock_notification_auth_requested"
        static let unlockStats = "owlock_unlock_stats"

        // 应用更新与首次自签名引导
        static let autoCheckUpdates = "owlock_auto_check_updates"
        static let lastUpdateCheckTs = "owlock_last_update_check_ts"
        static let openPanelAfterBootstrap = "owlock_open_panel_after_bootstrap"
        static let bootstrapSignSkippedVersion = "owlock_bootstrap_sign_skipped_version"
    }

    // MARK: - 主界面 · 设备与解锁/锁屏

    static let filterPhonesAndWatchesOnly: Bool = true
    static let unlockEnabled: Bool = true
    static let unlockOnApproach: Bool = true
    static let unlockOnInput: Bool = true
    static let minRssiThreshold: Double = -87.0
    static let maxRssiThreshold: Double = -48.0
    static let unlockRssiThreshold: Double = -64.0
    static let lockRssiThreshold: Double = -74.0
    /// 解锁与锁屏阈值低于此间距（dB）时在界面显示按需防抖提醒
    static let narrowThresholdGapWarning: Int = 6
    /// 「一键拉开」与距离校准保底使用的安全间隔（dB）
    static let recommendedThresholdGap: Double = 8.0
    static let manualLockCooldownSeconds: Double = 5.0
    static let autoLockOnLeave: Bool = true
    static let autoLockDelaySeconds: Double = 5.0

    // MARK: - 设置 · 智能锁屏与离开策略

    static let preventLockOnDisplayAssertion: Bool = false
    static let preventLockOnAudioPlayback: Bool = false
    static let pauseMediaOnLeaveLock: Bool = false
    static let leaveAction: LeaveAction = .lockAndSleepDisplay
    static let quietHoursEnabled: Bool = false
    static let quietStartHour: Int = 23
    static let quietEndHour: Int = 8
    static let leaveShortcutName: String = ""
    static let returnShortcutName: String = ""

    // MARK: - 设置 · 安全与多机协作

    static let strictManualLock: Bool = false
    static let sudoUnlockEnabled: Bool = false
    static let lanConflictDetectionEnabled: Bool = false
    static let lanSignalRelayEnabled: Bool = false

    // MARK: - 设置 · 通用与更新

    static let appLanguage: AppLanguage = .system
    static let appAppearance: AppAppearance = .system
    static let autoCheckUpdates: Bool = true
    static let debugTraceEnabled: Bool = false

    // MARK: - Helpers

    static func clampRssi(_ value: Double) -> Double {
        min(maxRssiThreshold, max(minRssiThreshold, value.rounded()))
    }

    static func bool(_ key: String, default fallback: Bool, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    static func double(_ key: String, default fallback: Double, in defaults: UserDefaults = .standard) -> Double {
        defaults.object(forKey: key) as? Double ?? fallback
    }

    static func int(_ key: String, default fallback: Int, in defaults: UserDefaults = .standard) -> Int {
        defaults.object(forKey: key) as? Int ?? fallback
    }

    static func string(_ key: String, default fallback: String, in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: key) ?? fallback
    }
}
