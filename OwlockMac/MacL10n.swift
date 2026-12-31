import Foundation
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case light = "light"
    case dark = "dark"
    case system = "system"

    var id: String { rawValue }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    func optionTitle(in lang: AppLanguage) -> String {
        switch self {
        case .light:
            return lang.t("浅色", "淺色", "Light")
        case .dark:
            return lang.t("深色", "深色", "Dark")
        case .system:
            return lang.t("自动", "自動", "Auto")
        }
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"

    var id: String { rawValue }

    /// 将「跟随系统」解析为实际生效语言
    var resolved: AppLanguage {
        guard self == .system else { return self }
        let preferred = Locale.preferredLanguages.first?.lowercased() ?? "zh-hans"
        if preferred.hasPrefix("zh") {
            if preferred.hasPrefix("zh-hans") {
                return .zhHans
            }
            if preferred.hasPrefix("zh-hant") || preferred.contains("tw") || preferred.contains("hk") || preferred.contains("mo") {
                return .zhHant
            }
            return .zhHans
        }
        return .en
    }

    func t(_ zhHans: String, _ zhHant: String, _ en: String) -> String {
        switch resolved {
        case .zhHans, .system:
            return zhHans
        case .zhHant:
            return zhHant
        case .en:
            return en
        }
    }

    func optionTitle(in current: AppLanguage) -> String {
        switch self {
        case .system:
            return current.t("跟随系统", "跟隨系統", "System")
        case .zhHans:
            return "简体中文"
        case .zhHant:
            return "繁體中文"
        case .en:
            return "English"
        }
    }

    func shortDistance(for rssi: Double) -> String {
        let meters = OwlockDistance.estimatedMeters(for: rssi)
        switch resolved {
        case .zhHans, .system:
            return meters < 10.0 ? String(format: "约%.1fm", meters) : String(format: "约%.0fm", meters)
        case .zhHant:
            return meters < 10.0 ? String(format: "約%.1fm", meters) : String(format: "約%.0fm", meters)
        case .en:
            return meters < 10.0 ? String(format: "~%.1fm", meters) : String(format: "~%.0fm", meters)
        }
    }

    func distanceText(for rssi: Double) -> String {
        let meters = OwlockDistance.estimatedMeters(for: rssi)
        switch resolved {
        case .zhHans, .system:
            return meters < 10.0 ? String(format: "约 %.1f 米", meters) : String(format: "约 %.0f 米", meters)
        case .zhHant:
            return meters < 10.0 ? String(format: "約 %.1f 公尺", meters) : String(format: "約 %.0f 公尺", meters)
        case .en:
            return meters < 10.0 ? String(format: "~%.1fm", meters) : String(format: "~%.0fm", meters)
        }
    }
}
