import Foundation

// MARK: - BLE Device Model

struct SingleModeDevice: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var name: String
    var rssi: Int
    var isAppleDevice: Bool
    var isComputer: Bool? = nil
    /// 通过标准 BLE GATT 设备信息服务 (0x180A / 0x2A24) 读取到的硬件型号（如 "MacBookPro15,2"、"Watch5,2"、"iPhone16,1"）
    var hardwareModel: String? = nil
}

// MARK: - Feature 13: 离开动作三选一

enum LeaveAction: String, CaseIterable, Identifiable, Sendable {
    case lockOnly = "lockOnly"
    case lockAndSleepDisplay = "lockAndSleepDisplay"
    case startScreenSaver = "startScreenSaver"

    var id: String { rawValue }

    func optionTitle(in lang: AppLanguage) -> String {
        switch self {
        case .lockOnly:
            return lang.s("perm.lock_screen_only")
        case .lockAndSleepDisplay:
            return lang.s("perm.lock_sleep_display")
        case .startScreenSaver:
            return lang.s("perm.start_screen_saver")
        }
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

// MARK: - Feature 21: 本地离线解锁统计

struct UnlockStats: Codable, Equatable, Sendable {

    private static let storageKey = OwlockDefaults.Key.unlockStats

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
