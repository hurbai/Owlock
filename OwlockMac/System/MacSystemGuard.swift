import Foundation
import CoreAudio
import IOKit
import IOKit.pwr_mgt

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

            var names: [String] = []
            if let result = try? SubprocessRunner.run(shortcutsExecutablePath, arguments: ["list"]),
               result.status == 0 {
                names = result.stdout
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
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
            // 用户自定义快捷指令可能运行较长时间，且已在后台 .utility 队列异步执行，不设强杀超时
            _ = try? SubprocessRunner.runQuiet(shortcutsExecutablePath, arguments: ["run", trimmed], timeout: 0)
        }
    }
}
