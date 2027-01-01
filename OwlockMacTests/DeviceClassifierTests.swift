import XCTest
@testable import Owlock

final class DeviceClassifierTests: XCTestCase {

    private func makeDevice(
        name: String,
        isAppleDevice: Bool = false,
        isComputer: Bool? = nil,
        hardwareModel: String? = nil
    ) -> SingleModeDevice {
        SingleModeDevice(
            id: UUID(),
            name: name,
            rssi: -60,
            isAppleDevice: isAppleDevice,
            isComputer: isComputer,
            hardwareModel: hardwareModel
        )
    }

    // MARK: - Apple Silicon Mac13/14/15/16,x & GATT Hardware Models

    func testAppleSiliconMacModelsIconsAndExclusion() {
        let macMinis = ["Mac14,3", "Mac14,12", "Mac16,10", "Mac16,11", "Macmini9,1"]
        for model in macMinis {
            let dev = makeDevice(name: "Custom Work Box", isAppleDevice: true, hardwareModel: model)
            XCTAssertEqual(DeviceClassifier.iconName(for: dev), "macmini", "Model \(model)")
            XCTAssertEqual(DeviceClassifier.classifyHardwareModel(model), .macComputer)
            XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: dev.name, modelIdentifier: model, isAppleDevice: true))
        }

        let macStudios = ["Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14", "Mac15,14", "Mac16,9"]
        for model in macStudios {
            let dev = makeDevice(name: "Render Box", isAppleDevice: true, hardwareModel: model)
            XCTAssertEqual(DeviceClassifier.iconName(for: dev), "macstudio", "Model \(model)")
            XCTAssertEqual(DeviceClassifier.classifyHardwareModel(model), .macComputer)
            XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: dev.name, modelIdentifier: model, isAppleDevice: true))
        }

        let desktopMacs = ["Mac14,8", "Mac15,4", "Mac15,5", "Mac16,2", "Mac16,3", "iMac21,1", "MacPro7,1"]
        for model in desktopMacs {
            let dev = makeDevice(name: "Studio Display Host", isAppleDevice: true, hardwareModel: model)
            XCTAssertEqual(DeviceClassifier.iconName(for: dev), "desktopcomputer", "Model \(model)")
            XCTAssertEqual(DeviceClassifier.classifyHardwareModel(model), .macComputer)
            XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: dev.name, modelIdentifier: model, isAppleDevice: true))
        }

        let macBooks = ["Mac15,3", "Mac15,6", "Mac16,1", "MacBookPro18,1", "MacBookAir10,1"]
        for model in macBooks {
            let dev = makeDevice(name: "Travel Machine", isAppleDevice: true, hardwareModel: model)
            XCTAssertEqual(DeviceClassifier.iconName(for: dev), "laptopcomputer", "Model \(model)")
            XCTAssertEqual(DeviceClassifier.classifyHardwareModel(model), .macComputer)
            XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: dev.name, modelIdentifier: model, isAppleDevice: true))
        }
    }

    func testPhoneWatchAndNonPhoneAppleModels() {
        let iphone = makeDevice(name: "Renamed Pocket Key", isAppleDevice: true, hardwareModel: "iPhone16,1")
        XCTAssertEqual(DeviceClassifier.iconName(for: iphone), "iphone.gen3")
        XCTAssertTrue(DeviceClassifier.isPhoneOrWatchCandidate(name: iphone.name, modelIdentifier: iphone.hardwareModel, isAppleDevice: true))

        let watch = makeDevice(name: "Wrist Companion", isAppleDevice: true, hardwareModel: "Watch7,5")
        XCTAssertEqual(DeviceClassifier.iconName(for: watch), "applewatch")
        XCTAssertTrue(DeviceClassifier.isPhoneOrWatchCandidate(name: watch.name, modelIdentifier: watch.hardwareModel, isAppleDevice: true))

        let ipad = makeDevice(name: "Notes Slab", isAppleDevice: true, hardwareModel: "iPad14,5")
        XCTAssertEqual(DeviceClassifier.iconName(for: ipad), "ipad")
        XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: ipad.name, modelIdentifier: ipad.hardwareModel, isAppleDevice: true))

        let tv = makeDevice(name: "Living Room", isAppleDevice: true, hardwareModel: "AppleTV14,1")
        XCTAssertEqual(DeviceClassifier.iconName(for: tv), "tv")
        XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: tv.name, modelIdentifier: tv.hardwareModel, isAppleDevice: true))

        let homepod = makeDevice(name: "Desk Audio", isAppleDevice: true, hardwareModel: "AudioAccessory6,1")
        XCTAssertEqual(DeviceClassifier.iconName(for: homepod), "homepod")
        XCTAssertFalse(DeviceClassifier.isPhoneOrWatchCandidate(name: homepod.name, modelIdentifier: homepod.hardwareModel, isAppleDevice: true))
    }

    // MARK: - Custom Names, LAN Hosts & BLE Protocol Rules

    func testCustomNamesAndProtocolRules() {
        // Custom-named Apple phone via Continuity Nearby Info (0x10) — including "Tag" substring
        XCTAssertTrue(
            DeviceClassifier.isPhoneOrWatchCandidate(
                name: "Alice Tag Key",
                isAppleDevice: true,
                appleContinuityType: 0x10
            )
        )

        // Known LAN Mac host name is excluded even with Continuity Nearby Info
        XCTAssertFalse(
            DeviceClassifier.isPhoneOrWatchCandidate(
                name: "Office-Studio",
                isAppleDevice: true,
                knownLanMacHostNames: ["office-studio"],
                appleContinuityType: 0x10
            )
        )

        // BLE HID service (0x1812) is always excluded
        XCTAssertFalse(
            DeviceClassifier.isPhoneOrWatchCandidate(
                name: "Custom Device",
                isAppleDevice: true,
                appleContinuityType: 0x10,
                serviceUUIDs: ["1812"]
            )
        )

        // AirPods (0x07), AirPlay (0x09), FindMy (0x12) excluded
        for excludedType: UInt8 in [0x05, 0x06, 0x07, 0x09, 0x12] {
            XCTAssertFalse(
                DeviceClassifier.isPhoneOrWatchCandidate(
                    name: "Mystery Apple",
                    isAppleDevice: true,
                    appleContinuityType: excludedType
                )
            )
        }
    }

    // MARK: - zh-Hans, zh-Hant & English Filtering and Icons

    func testZhHansAndZhHantPhoneAndWatchCandidates() {
        let phoneAndWatchCases: [(String, String)] = [
            ("我的手机", "iphone.gen3"),
            ("我的手機", "iphone.gen3"),
            ("Galaxy S24 Ultra", "iphone.gen3"),
            ("Pixel 9 Pro", "iphone.gen3"),
            ("Xiaomi 15", "iphone.gen3"),
            ("运动手表", "applewatch"),
            ("小華的手錶", "applewatch"),
            ("小米手环 9", "applewatch"),
            ("智慧手環", "applewatch"),
            ("Garmin Fenix 8", "applewatch")
        ]

        for (name, expectedIcon) in phoneAndWatchCases {
            XCTAssertTrue(
                DeviceClassifier.isPhoneOrWatchCandidate(name: name),
                "Expected '\(name)' to be included as phone/watch candidate"
            )
            XCTAssertEqual(
                DeviceClassifier.iconName(for: makeDevice(name: name)),
                expectedIcon,
                "Unexpected icon for '\(name)'"
            )
        }
    }

    func testZhHansAndZhHantPeripheralExclusionsAndIcons() {
        let peripheralCases: [(String, String)] = [
            ("罗技机械键盘", "keyboard"),
            ("羅技無線鍵盤", "keyboard"),
            ("无线鼠标", "computermouse"),
            ("無線滑鼠", "computermouse"),
            ("妙控触控板", "computermouse"),
            ("巧控觸控板", "computermouse"),
            ("蓝牙耳机", "airpodspro"),
            ("藍牙耳機", "airpodspro"),
            ("Sony WH-1000XM5", "headphones"),
            ("头戴式降噪", "headphones"),
            ("頭戴式耳罩", "headphones"),
            ("客厅电视", "tv"),
            ("客廳電視", "tv"),
            ("桌面音箱", "hifispeaker"),
            ("客廳音響", "hifispeaker"),
            ("桌上型電腦", "desktopcomputer"),
            ("办公笔记本", "laptopcomputer"),
            ("商務筆記本", "laptopcomputer"),
            ("iPad Pro", "ipad")
        ]

        for (name, expectedIcon) in peripheralCases {
            XCTAssertFalse(
                DeviceClassifier.isPhoneOrWatchCandidate(name: name),
                "Expected peripheral '\(name)' to be excluded from phone/watch filter"
            )
            XCTAssertEqual(
                DeviceClassifier.iconName(for: makeDevice(name: name)),
                expectedIcon,
                "Unexpected icon for peripheral '\(name)'"
            )
        }

        // Generic unknown non-Apple device falls back to antenna icon
        XCTAssertEqual(
            DeviceClassifier.iconName(for: makeDevice(name: "Custom Sensor 42")),
            "antenna.radiowaves.left.and.right"
        )
    }
}
