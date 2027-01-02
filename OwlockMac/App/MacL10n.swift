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
            return lang.s("common.light")
        case .dark:
            return lang.s("common.dark")
        case .system:
            return lang.s("common.auto")
        }
    }
}

/// 标准 `.lproj` 本地化语言管理（支持应用内免重启实时切换，新增语言只需添加 `<lang>.lproj/Localizable.strings` 并在下方增加枚举项）
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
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

    private nonisolated(unsafe) static var bundleCache: [String: Bundle] = [:]
    private static let bundleCacheLock = NSLock()

    private static func localizedBundle(for code: String) -> Bundle {
        bundleCacheLock.lock()
        defer { bundleCacheLock.unlock() }
        if let cached = bundleCache[code] {
            return cached
        }
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            bundleCache[code] = bundle
            return bundle
        }
        return Bundle.main
    }

    /// 从 `.lproj/Localizable.strings` 读取文案（若社区新增语言漏翻某条 key，自动兜底回退英文再回退简体中文）
    func s(_ key: String) -> String {
        lookupExisting(key) ?? key
    }

    private func lookupExisting(_ key: String) -> String? {
        let missing = "__OWLOCK_MISSING__"
        let code = resolved.rawValue
        let primary = Self.localizedBundle(for: code).localizedString(forKey: key, value: missing, table: "Localizable")
        if primary != missing {
            return primary
        }
        if code != "en" {
            let fallbackEn = Self.localizedBundle(for: "en").localizedString(forKey: key, value: missing, table: "Localizable")
            if fallbackEn != missing {
                return fallbackEn
            }
        }
        if code != "zh-Hans" {
            let fallbackZh = Self.localizedBundle(for: "zh-Hans").localizedString(forKey: key, value: missing, table: "Localizable")
            if fallbackZh != missing {
                return fallbackZh
            }
        }
        return nil
    }

    /// 安全格式化本地化模板（支持 `%1$@`、`%2$@` 任意词序调整及顺序 `%@`；
    /// 参数以 `@` 开头且对应 key 确实存在于词典时才作为嵌套本地化 key 展开，避免以 `@` 开头的蓝牙设备名被误裁切）
    func render(key: String, args: [String]) -> String {
        let template = s(key)
        guard !args.isEmpty else { return template }
        let resolvedArgs = args.map { arg -> String in
            if arg.hasPrefix("@"), arg.count > 1,
               let localized = lookupExisting(String(arg.dropFirst())) {
                return localized
            }
            return arg
        }
        var output = template
        for (idx, value) in resolvedArgs.enumerated() {
            output = output.replacingOccurrences(of: "%\(idx + 1)$@", with: value)
        }
        if output.contains("%@") {
            for value in resolvedArgs {
                if let range = output.range(of: "%@") {
                    output.replaceSubrange(range, with: value)
                }
            }
        }
        return output
    }

    func f(_ key: String, _ args: String...) -> String {
        render(key: key, args: args)
    }

    func optionTitle(in current: AppLanguage) -> String {
        switch self {
        case .system:
            return current.s("common.system")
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
        if meters < 10.0 {
            return f("distance.short", String(format: "%.1f", meters))
        }
        return f("distance.short_far", String(format: "%.0f", meters))
    }

    func distanceText(for rssi: Double) -> String {
        let meters = OwlockDistance.estimatedMeters(for: rssi)
        if meters < 10.0 {
            return f("distance.full", String(format: "%.1f", meters))
        }
        return f("distance.full_far", String(format: "%.0f", meters))
    }
}
