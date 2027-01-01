import Foundation

/// 统一蓝牙设备分类与 SF Symbol 图标映射器（单一真相来源）：
/// 统一覆盖简体中文、繁体中文（鍵盤/滑鼠/觸控板/耳機/電視/手機/手錶/手環等）、英文关键词以及 GATT `0x180A/0x2A24` 硬件型号规则，
/// 保证 BLE 扫描列表过滤与界面设备图标显示始终一致。
enum DeviceClassifier {

    enum HardwareModelCategory: Equatable, Sendable {
        case macComputer
        case phoneOrWatch
        case otherNonPhoneOrWatch
    }

    // MARK: - Apple Silicon & Intel Model Identifier Tables

    private static let macMiniModels: Set<String> = [
        "mac14,3", "mac14,12", "mac16,10", "mac16,11"
    ]

    private static let macStudioModels: Set<String> = [
        "mac13,1", "mac13,2", "mac14,13", "mac14,14", "mac15,14", "mac16,9"
    ]

    private static let desktopMacModels: Set<String> = [
        "mac14,8", "mac15,4", "mac15,5", "mac16,2", "mac16,3"
    ]

    // MARK: - Unified Keyword Tables (zh-Hans + zh-Hant + en)

    private static let macMiniKeywords = [
        "mac mini", "mac-mini", "macmini"
    ]

    private static let macStudioKeywords = [
        "mac studio", "mac-studio"
    ]

    private static let desktopKeywords = [
        "imac", "mac pro", "desktop", "台式", "桌上型", "桌機"
    ]

    private static let laptopKeywords = [
        "macbook", "'s mac", "的mac", "的 mac",
        "laptop", "notebook", "thinkpad", "matebook", "surface",
        "电脑", "電腦", "笔记本", "筆記本"
    ]

    private static let tabletKeywords = [
        "ipad", "galaxy tab", "matepad", "mi pad", "redmi pad"
    ]

    private static let watchAndBandKeywords = [
        "watch", "手表", "手錶", "手环", "手環", "band",
        "garmin", "amazfit", "coros", "fitbit", "suunto"
    ]

    private static let phoneKeywords = [
        "iphone", "phone", "手机", "手機",
        "galaxy", "pixel", "xiaomi", "redmi", "huawei", "honor",
        "oppo", "vivo", "oneplus", "realme", "iqoo", "meizu",
        "nothing", "xperia"
    ]

    private static let headphoneKeywords = [
        "beats", "sony wh", "headphone", "头戴", "頭戴"
    ]

    private static let earbudKeywords = [
        "airpods", "freebuds", "buds", "sony wf", "earbuds", "earbud", "耳机", "耳機"
    ]

    private static let keyboardKeywords = [
        "magic keyboard", "keyboard", "键盘", "鍵盤",
        "hhkb", "keychron", "mx keys", "filco"
    ]

    private static let mouseAndTrackpadKeywords = [
        "magic mouse", "magic trackpad", "mouse", "鼠标", "滑鼠",
        "trackpad", "触控板", "觸控板",
        "mx master", "mx anywhere", "triathlon", "logi m"
    ]

    private static let speakerKeywords = [
        "homepod", "speaker", "音箱", "音響", "喇叭",
        "soundlink", "jbl", "marshall", "bose ", "bose-"
    ]

    private static let tvKeywords = [
        "apple tv", "电视", "電視"
    ]

    private static let otherPeripheralExclusionKeywords = [
        "logitech", "logi ", "logi-", "razer", "pencil"
    ]

    /// 明确非手机/手表的名称关键词合集（不排除 "tag"，避免误伤改名手机）
    private static let excludedNameKeywords: [String] =
        macMiniKeywords
        + macStudioKeywords
        + desktopKeywords
        + laptopKeywords
        + tabletKeywords
        + headphoneKeywords
        + earbudKeywords
        + keyboardKeywords
        + mouseAndTrackpadKeywords
        + speakerKeywords
        + tvKeywords
        + otherPeripheralExclusionKeywords

    private static let includedPhoneOrWatchKeywords: [String] =
        phoneKeywords + watchAndBandKeywords

    // MARK: - Classification Helpers

    static func classifyHardwareModel(_ modelIdentifier: String?) -> HardwareModelCategory? {
        guard let raw = modelIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("iphone") || lower.hasPrefix("watch") || lower.hasPrefix("applewatch") {
            return .phoneOrWatch
        }
        if lower.hasPrefix("mac") || lower.hasPrefix("imac") {
            return .macComputer
        }
        if lower.hasPrefix("ipad")
            || lower.hasPrefix("appletv")
            || lower.hasPrefix("audioaccessory")
            || lower.hasPrefix("airpods")
            || lower.hasPrefix("beats") {
            return .otherNonPhoneOrWatch
        }
        return nil
    }

    static func isKnownComputerHost(name: String, knownHostNames: Set<String>) -> Bool {
        guard !knownHostNames.isEmpty else { return false }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        if knownHostNames.contains(normalized) {
            return true
        }
        return knownHostNames.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalized
        }
    }

    static func isExcludedByName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return excludedNameKeywords.contains { lower.contains($0) }
    }

    /// 综合硬件型号、局域网/系统已识别电脑主机名、BLE 协议特征（HID 服务、Apple Continuity 类型）与多语言名称关键词，
    /// 判断指定设备是否属于「只看手机/手表」候选集合。
    static func isPhoneOrWatchCandidate(
        name: String,
        modelIdentifier: String? = nil,
        isAppleDevice: Bool = false,
        knownLanMacHostNames: Set<String> = [],
        appleContinuityType: UInt8? = nil,
        serviceUUIDs: [String] = []
    ) -> Bool {
        // 1. 最高优先级：GATT 0x180A/0x2A24 硬件型号明确分类
        if let modelCategory = classifyHardwareModel(modelIdentifier) {
            return modelCategory == .phoneOrWatch
        }

        // 2. 局域网 Bonjour 或系统蓝牙 CoD 已识别的电脑主机名直接排除
        if isKnownComputerHost(name: name, knownHostNames: knownLanMacHostNames) {
            return false
        }

        // 3. BLE 协议层硬排除：HID 键鼠/手柄 (0x1812)、AirPods/Beats (0x07)、AirPlay/HomePod (0x09)、AirDrop/HomeKit (0x05/0x06)、FindMy (0x12)
        if serviceUUIDs.contains(where: { $0.uppercased() == "1812" }) {
            return false
        }
        if isAppleDevice, let t = appleContinuityType,
           (t == 0x07 || t == 0x09 || t == 0x05 || t == 0x06 || t == 0x12) {
            return false
        }

        // 4. 明确非手机/手表外设名称排除（含简繁中文与英文，不排除 "tag"）
        if isExcludedByName(name) {
            return false
        }

        // 5. 协议层放行：Apple Nearby Info (0x10) / Handoff (0x0C) / Nearby Action (0x0F)
        //    （已排除 Mac/iPad/AirPods/外设，自定义改名的 iPhone / Apple Watch 仍能正常显示）
        if isAppleDevice, let t = appleContinuityType,
           (t == 0x10 || t == 0x0C || t == 0x0F) {
            return true
        }

        // 6. 名称关键词匹配：iPhone / Apple Watch / 主流安卓手机 / 智能手表与手环（简繁英）
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if includedPhoneOrWatchKeywords.contains(where: { lower.contains($0) }) {
            return true
        }

        return false
    }

    // MARK: - SF Symbol Icon Mapping

    static func iconName(for device: SingleModeDevice) -> String {
        if let model = device.hardwareModel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !model.isEmpty {
            // 兼容 Apple Silicon 统一编号（Mac13/14/15/16,x）与 Intel/M1 旧命名
            if model.hasPrefix("macmini") || macMiniModels.contains(model) { return "macmini" }
            if model.hasPrefix("macstudio") || macStudioModels.contains(model) { return "macstudio" }
            if model.hasPrefix("imac") || model.hasPrefix("macpro") || desktopMacModels.contains(model) {
                return "desktopcomputer"
            }
            if model.hasPrefix("macbook") || model.hasPrefix("mac") { return "laptopcomputer" }
            if model.hasPrefix("watch") { return "applewatch" }
            if model.hasPrefix("ipad") { return "ipad" }
            if model.hasPrefix("iphone") { return "iphone.gen3" }
            if model.hasPrefix("appletv") { return "tv" }
            if model.hasPrefix("audioaccessory") { return "homepod" }
        }

        let lower = device.name.lowercased()
        if macMiniKeywords.contains(where: { lower.contains($0) }) { return "macmini" }
        if macStudioKeywords.contains(where: { lower.contains($0) }) { return "macstudio" }
        if desktopKeywords.contains(where: { lower.contains($0) }) { return "desktopcomputer" }
        if device.isComputer == true || laptopKeywords.contains(where: { lower.contains($0) }) {
            return "laptopcomputer"
        }
        if watchAndBandKeywords.contains(where: { lower.contains($0) }) { return "applewatch" }
        if lower.contains("airpods") { return "airpodspro" }
        if headphoneKeywords.contains(where: { lower.contains($0) }) { return "headphones" }
        if earbudKeywords.contains(where: { lower.contains($0) }) { return "airpodspro" }
        if tabletKeywords.contains(where: { lower.contains($0) }) { return "ipad" }
        if keyboardKeywords.contains(where: { lower.contains($0) }) { return "keyboard" }
        if mouseAndTrackpadKeywords.contains(where: { lower.contains($0) }) { return "computermouse" }
        if lower.contains("homepod") { return "homepod" }
        if speakerKeywords.contains(where: { lower.contains($0) })
            || lower == "bose" {
            return "hifispeaker"
        }
        if tvKeywords.contains(where: { lower.contains($0) }) { return "tv" }
        if phoneKeywords.contains(where: { lower.contains($0) }) || device.isAppleDevice {
            return "iphone.gen3"
        }
        return "antenna.radiowaves.left.and.right"
    }
}
