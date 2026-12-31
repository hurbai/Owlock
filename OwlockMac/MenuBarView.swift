import SwiftUI

extension Notification.Name {
    static let owlockPanelDidClose = Notification.Name("owlockPanelDidClose")
}

enum PanelPage {
    case main
    case settings
    case logs
}

struct MenuBarView: View {
    @ObservedObject var controller: MacAppController
    @Environment(\.colorScheme) var colorScheme
    @State var currentPage: PanelPage = .main
    @State var logKeyOnly = true
    @State var recentLogs: [MacAppController.LogEntry] = []
    @State private var anchoredPageHeight: CGFloat = 480
    @State var isEditingPassword = false
    @State var showDeletePasswordConfirm = false
    @State private var scrollSettingsToUpdate = false
    @State private var settingsUpdateScrollPulse = 0
    @State private var editingSingleDeviceId: UUID? = nil
    @State private var showSignalChart = true
    @State private var singleRenameInput = ""
    @State var passwordInput = ""

    var lang: AppLanguage { controller.appLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            switch currentPage {
            case .settings:
                VStack(alignment: .leading, spacing: 10) {
                    settingsNavRow
                    SlimScrollView(
                        indicatorOffsetX: 6,
                        trailingInset: 2,
                        scrollToTargetID: scrollSettingsToUpdate ? "settings_bottom_anchor" : nil,
                        scrollPulse: settingsUpdateScrollPulse
                    ) {
                        VStack(alignment: .leading, spacing: 0) {
                            VStack(alignment: .leading, spacing: 9) {
                                passwordCard
                                smartLockCard
                                shortcutsCard
                                systemCard
                                updateCard
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("settings_bottom_anchor")
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .onChange(of: controller.updater.state) { _, newState in
                        guard currentPage == .settings else { return }
                        // 回到 .idle（例如“已是最新版本”4秒后自动消失）或下载进度高频刷新时绝不抢滚到底部
                        switch newState {
                        case .idle:
                            return
                        case .downloading(let progress, _) where progress > 0.01:
                            return
                        default:
                            break
                        }
                        scrollSettingsToUpdate = true
                        settingsUpdateScrollPulse &+= 1
                    }
                }
                .frame(height: anchoredPageHeight, alignment: .top)
                settingsFooterSection
            case .logs:
                VStack(alignment: .leading, spacing: 10) {
                    logsNavRow
                    statsStrip
                    logsCard
                        .frame(maxHeight: .infinity)
                }
                .frame(height: anchoredPageHeight, alignment: .top)
                logsFooterSection
            case .main:
                VStack(alignment: .leading, spacing: 10) {
                    if controller.isPaused {
                        pausedBanner
                    }

                    if !controller.isAccessibilityGranted {
                        permissionBanner
                    }

                    if controller.updater.hasUnseenAvailableUpdate,
                       case .available(let release) = controller.updater.state {
                        updateBanner(release: release)
                    }

                    if !controller.hasPassword {
                        passwordCard
                    }

                    if let conflict = visibleLanConflict {
                        lanConflictBanner(conflict)
                    }

                    deviceCard
                    proximityCard
                }
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { updateAnchoredHeight(geo.size.height) }
                            .onChange(of: geo.size.height) { _, newHeight in updateAnchoredHeight(newHeight) }
                    }
                )
                footerSection
            }
        }
        .padding(12)
        .frame(width: 316)
        .preferredColorScheme(controller.appAppearance.preferredColorScheme)
        .onReceive(NotificationCenter.default.publisher(for: .owlockPanelDidClose)) { _ in
            currentPage = .main
            scrollSettingsToUpdate = false
            controller.updater.clearTransientStatus()
            isEditingPassword = false
            showDeletePasswordConfirm = false
            editingSingleDeviceId = nil
            passwordInput = ""
        }
    }

    private func updateAnchoredHeight(_ height: CGFloat) {
        guard height > 100 else { return }
        let measured = min(760, max(360, height.rounded()))
        if abs(measured - anchoredPageHeight) >= 1 {
            anchoredPageHeight = measured
        }
    }

    var uiGreen: Color { colorScheme == .dark ? Color(red: 0.28, green: 0.84, blue: 0.48) : .green }
    var uiOrange: Color { colorScheme == .dark ? Color(red: 0.95, green: 0.56, blue: 0.16) : .orange }
    var uiOrangeButtonFill: Color { colorScheme == .dark ? Color(red: 0.82, green: 0.43, blue: 0.08) : .orange }
    var uiRedButtonFill: Color { colorScheme == .dark ? Color(red: 0.78, green: 0.17, blue: 0.19) : .red }
    var uiBlue: Color { colorScheme == .dark ? Color(red: 0.36, green: 0.65, blue: 1.0) : .blue }

    func destructivePillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(uiRedButtonFill)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(colorScheme == .dark ? 0.22 : 0.16))
                    .frame(width: 40, height: 40)
                Image((controller.isPhoneConnected && !controller.isPaused) ? "MenuBarOwlAwake" : "MenuBarOwlSleep")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 26, height: 26)
                    .foregroundStyle(statusColor)
            }
            .compositingGroup()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("Owlock")
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize()
                    Spacer()
                    if let rssi = controller.currentRSSI {
                        let pillColor = controller.isPaused ? Color.secondary : (inRange ? uiGreen : uiOrange)
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showSignalChart.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(pillColor)
                                    .frame(width: 6, height: 6)
                                Text("\(lang.shortDistance(for: Double(rssi))) · \(rssi) dBm")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(pillColor.opacity(colorScheme == .dark ? 0.20 : 0.14))
                            .foregroundStyle(pillColor)
                            .clipShape(Capsule())
                            .compositingGroup()
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help(showSignalChart
                              ? lang.t("点击收起 60 秒信号曲线", "點擊收起 60 秒訊號曲線", "Hide 60s signal chart")
                              : lang.t("点击展开 60 秒信号曲线", "點擊展開 60 秒訊號曲線", "Show 60s signal chart"))
                    }
                    pauseControlButton
                }
                Text(controller.lastEventText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var pauseControlButton: some View {
        if controller.isPaused {
            Button {
                controller.resumeAutomation()
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(uiOrange.opacity(0.20))
                    .foregroundStyle(uiOrange)
                    .clipShape(Circle())
                    .compositingGroup()
            }
            .buttonStyle(.plain)
            .help(lang.t("恢复自动锁屏与解锁", "恢復自動鎖屏與解鎖", "Resume auto-lock & unlock"))
        } else {
            Menu {
                Button(lang.t("暂停 30 分钟", "暫停 30 分鐘", "Pause 30 min")) { controller.pauseAutomation(minutes: 30) }
                Button(lang.t("暂停 60 分钟", "暫停 60 分鐘", "Pause 60 min")) { controller.pauseAutomation(minutes: 60) }
                Divider()
                Button(lang.t("直到下次锁屏", "直到下次鎖屏", "Until next lock")) { controller.pauseUntilNextLockScreen() }
                Button(lang.t("直到手动恢复", "直到手動恢復", "Until resumed")) { controller.pauseAutomation(minutes: nil) }
            } label: {
                Image(systemName: "pause.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(Color.primary.opacity(0.07))
                    .foregroundStyle(.secondary)
                    .clipShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(lang.t("临时暂停自动锁屏与解锁", "暫時暫停自動鎖屏與解鎖", "Temporarily pause"))
        }
    }

    private var pausedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(uiOrange)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(lang.t("已暂停感应", "已暫停感應", "Paused"))
                    .font(.system(size: 12, weight: .semibold))
                Text(controller.pauseStatusDetail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.resumeAutomation()
            } label: {
                Text(lang.t("恢复", "恢復", "Resume"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(uiOrangeButtonFill)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(uiOrange.opacity(colorScheme == .dark ? 0.18 : 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .compositingGroup()
    }

    private var statusColor: Color {
        if controller.isPaused { return uiOrange }
        if !controller.isEnabled { return .secondary }
        if controller.isPhoneConnected && controller.hasActivePairedDevice {
            return inRange ? uiGreen : uiOrange
        }
        return uiBlue
    }

    private var inRange: Bool {
        guard let rssi = controller.currentRSSI else { return false }
        return Double(rssi) >= controller.rssiThreshold
    }

    private var visibleLanConflict: MacLanCoordinator.ConflictNotice? {
        guard controller.lanConflictDetectionEnabled else { return nil }
        // 若正在进行局域网同桌协作，始终展示轻提示条；否则按用户是否点过忽略过滤
        if let relaying = controller.lanConflicts.first(where: { $0.isActivelyRelaying }) {
            return relaying
        }
        return controller.lanConflicts.first { notice in
            controller.dismissedLanConflictSignature != notice.signature
        }
    }

    private func lanConflictBanner(_ conflict: MacLanCoordinator.ConflictNotice) -> some View {
        let deviceLabel = conflict.deviceNames.joined(separator: "、")
        let isRelayActive = conflict.isActivelyRelaying || controller.activeLanRelayPeerName == conflict.peerHostName
        let waitingPeerRelay = controller.lanSignalRelayEnabled && !conflict.peerRelayEnabled
        let tint: Color = isRelayActive ? uiBlue : uiOrange

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isRelayActive ? "wifi.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(tint)
                .font(.system(size: 13.5))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if isRelayActive {
                    Text(lang.t("同桌局域网协作中", "同桌區域網路協作中", "LAN Desk Collaboration Active"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(lang.t(
                        "正与「\(conflict.peerHostName)」共享「\(deviceLabel)」信号",
                        "正與「\(conflict.peerHostName)」共享「\(deviceLabel)」訊號",
                        "Sharing \"\(deviceLabel)\" signal with \(conflict.peerHostName)"
                    ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(lang.t(
                        conflict.peerHoldingActiveBLE ? "检测到另一台 Mac 正连接此设备" : "检测到多台 Mac 绑定同一设备",
                        conflict.peerHoldingActiveBLE ? "偵測到另一台 Mac 正連接此裝置" : "偵測到多台 Mac 綁定同一裝置",
                        conflict.peerHoldingActiveBLE ? "Another Mac Is Connected" : "Shared Device Detected on LAN"
                    ))
                    .font(.system(size: 11.5, weight: .semibold))

                    Text(waitingPeerRelay
                         ? lang.t(
                             "已在对端「\(conflict.peerHostName)」发现「\(deviceLabel)」，请在对方设置中也开启「同桌多机信号共享」",
                             "已在對端「\(conflict.peerHostName)」發現「\(deviceLabel)」，請在對方設定中也開啟「同桌多機訊號共享」",
                             "Also enable \"Same-Desk Signal Sharing\" on \(conflict.peerHostName) to collaborate"
                         )
                         : lang.t(
                             "局域网内的「\(conflict.peerHostName)」\(conflict.peerHoldingActiveBLE ? "正连接" : "也绑定了")「\(deviceLabel)」，可能互相抢占蓝牙",
                             "區域網路內的「\(conflict.peerHostName)」\(conflict.peerHoldingActiveBLE ? "正連接" : "也綁定了")「\(deviceLabel)」，可能互相搶佔藍牙",
                             "\(conflict.peerHostName) on LAN \(conflict.peerHoldingActiveBLE ? "is connected to" : "also bound") \"\(deviceLabel)\""
                         ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if !controller.lanSignalRelayEnabled {
                        HStack(spacing: 6) {
                            Button {
                                controller.enableLanSignalRelayFromBanner()
                            } label: {
                                Text(lang.t("开启同桌协作", "開啟同桌協作", "Enable Desk Sync"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(uiBlue)
                                    .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 2)
                    }
                }
            }

            Spacer(minLength: 2)

            if !isRelayActive {
                Button {
                    controller.dismissLanConflictNotice(conflict)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(lang.t("暂时忽略本次提醒", "暫時忽略本次提醒", "Dismiss for now"))
            }
        }
        .padding(9)
        .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.11))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Permission Banner

    private var permissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(lang.t("需要辅助功能权限", "需要輔助使用權限", "Accessibility Required"))
                    .font(.system(size: 12, weight: .semibold))
                Text(lang.t("授权后才能在锁屏时自动输入密码", "授權後才能在鎖屏時自動輸入密碼", "Needed to enter password on lock screen"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                MacUnlocker.openAccessibilitySettings()
            } label: {
                Text(lang.t("去授权", "去授權", "Grant"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(uiOrangeButtonFill)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func updateBanner(release: MacUpdateManager.ReleaseInfo) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(uiBlue)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(lang.t(
                    "发现新版本 v\(release.version)",
                    "發現新版本 v\(release.version)",
                    "Update Available: v\(release.version)"
                ))
                .font(.system(size: 12, weight: .semibold))
                Text(lang.t(
                    "支持一键更新并保留权限与设置",
                    "支援一鍵更新並保留權限與設定",
                    "One-click update preserving permissions"
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button {
                controller.refreshSystemStatus()
                controller.refreshAvailableShortcuts()
                showDeletePasswordConfirm = false
                isEditingPassword = false
                passwordInput = ""
                scrollSettingsToUpdate = true
                currentPage = .settings
            } label: {
                Text(lang.t("去更新", "去更新", "Update"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(uiBlue)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                controller.updater.dismissedBannerVersion = release.version
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .help(lang.t("暂时忽略", "暫時忽略", "Dismiss"))
        }
        .padding(10)
        .background(uiBlue.opacity(colorScheme == .dark ? 0.16 : 0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Device Card

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            singleDeviceContent

            if showSignalChart && controller.hasActivePairedDevice && !controller.rssiHistory.isEmpty {
                SignalHistoryChart(
                    samples: controller.rssiHistory,
                    unlockThreshold: controller.isEnabled ? controller.rssiThreshold : nil,
                    lockThreshold: controller.autoLockOnLeave ? controller.lockRssiThreshold : nil,
                    lineColor: controller.isPaused ? .secondary : (inRange ? .green : .orange),
                    lang: lang
                )
            }
        }
        .cardStyle()
    }

    @ViewBuilder
    private var singleDeviceContent: some View {
        if !controller.singleModeDevices.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(controller.singleModeDevices.enumerated()), id: \.element.id) { index, dev in
                    let liveRssi = controller.liveRSSI(forSingleDevice: dev.id)
                    let keyConnected = (liveRssi != nil)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 9) {
                            deviceIconBadge(systemName: Self.singleDeviceIconName(for: dev), connected: keyConnected)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(dev.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                if let rssi = liveRssi {
                                    Text(lang.t(
                                        "已连接 · \(lang.shortDistance(for: Double(rssi))) (\(rssi) dBm)",
                                        "已連線 · \(lang.shortDistance(for: Double(rssi))) (\(rssi) dBm)",
                                        "Connected · \(lang.shortDistance(for: Double(rssi))) (\(rssi) dBm)"
                                    ))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                } else {
                                    Text(lang.t("等待蓝牙信号", "等待藍牙訊號", "Scanning · Waiting"))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Button {
                                if editingSingleDeviceId == dev.id {
                                    editingSingleDeviceId = nil
                                } else {
                                    singleRenameInput = dev.name
                                    editingSingleDeviceId = dev.id
                                }
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .controlSize(.small)
                            .help(lang.t("重命名设备", "重新命名裝置", "Rename device"))

                            if controller.singleModeDevices.count == 1 {
                                Button(lang.t("更换设备", "更換裝置", "Change")) {
                                    editingSingleDeviceId = nil
                                    controller.unbindSingleModeDevice()
                                }
                                .controlSize(.small)
                            } else {
                                Button {
                                    if editingSingleDeviceId == dev.id {
                                        editingSingleDeviceId = nil
                                    }
                                    controller.removeSingleModeDevice(id: dev.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .controlSize(.small)
                                .help(lang.t("移除此钥匙", "移除此鑰匙", "Remove key"))
                            }
                        }

                        if editingSingleDeviceId == dev.id {
                            HStack(spacing: 6) {
                                TextField(lang.t("如 iPhone 15 Pro", "如 iPhone 15 Pro", "e.g. iPhone 15 Pro"), text: $singleRenameInput)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .onSubmit { commitSingleRename(for: dev.id) }
                                Button(lang.t("保存", "儲存", "Save")) {
                                    commitSingleRename(for: dev.id)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(singleRenameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }

                    if index < controller.singleModeDevices.count - 1 {
                        Divider().opacity(0.45)
                    }
                }

                if controller.singleModeDevices.count > 1 {
                    Text(lang.t("多钥匙已启用：任意一台在附近即免锁可解", "多鑰匙已啟用：任意一台在附近即免鎖可解", "Multi-key active: any key nearby unlocks & prevents auto-lock"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                if controller.isAddingSingleDevice {
                    Divider().opacity(0.45)
                    singleDeviceScannerList(isBackupPicker: true)
                } else if controller.singleModeDevices.count < MacAppController.maxSingleModeDevices {
                    Button {
                        editingSingleDeviceId = nil
                        controller.startAddingSingleDevice()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 11))
                            Text(lang.t(
                                "添加备用钥匙（最多 \(MacAppController.maxSingleModeDevices) 台）",
                                "新增備用鑰匙（最多 \(MacAppController.maxSingleModeDevices) 台）",
                                "Add Backup Key (up to \(MacAppController.maxSingleModeDevices))"
                            ))
                            .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.045))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(lang.t("同时绑定 Apple Watch 或备用手机", "同時綁定 Apple Watch 或備用手機", "Bind Apple Watch or backup phone"))
                }
            }
        } else {
            singleDeviceScannerList(isBackupPicker: false)
        }
    }

    private func singleDeviceScannerList(isBackupPicker: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(isBackupPicker
                     ? lang.t("选择备用钥匙", "選擇備用鑰匙", "Select backup key")
                     : lang.t("选择附近的蓝牙设备", "選擇附近的藍牙裝置", "Select a nearby device"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    controller.singleFilterPhonesAndWatchesOnly.toggle()
                } label: {
                    Text(controller.singleFilterPhonesAndWatchesOnly
                         ? lang.t("仅手机/手表", "僅手機/手錶", "Phones & Watches")
                         : lang.t("显示全部", "顯示全部", "Show All"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(controller.singleFilterPhonesAndWatchesOnly ? uiBlue : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((controller.singleFilterPhonesAndWatchesOnly ? uiBlue : Color.primary).opacity(0.10))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(controller.singleFilterPhonesAndWatchesOnly
                      ? lang.t("点击显示全部附近蓝牙设备", "點擊顯示全部附近藍牙裝置", "Click to show all nearby devices")
                      : lang.t("点击仅显示手机和手表", "點擊僅顯示手機和手錶", "Click to show phones & watches only"))

                if isBackupPicker {
                    Button(lang.t("取消", "取消", "Cancel")) {
                        controller.cancelAddingSingleDevice()
                    }
                    .controlSize(.small)
                }
            }

            if !isBackupPicker {
                Text(lang.t("提示：把手机贴近 Mac 会自动置顶并标绿「贴近」", "提示：把手機貼近 Mac 會自動置頂並標綠「貼近」", "Tip: Hold your device close to Mac to highlight it"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            if controller.singleDiscoveredDevices.isEmpty {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(lang.t("正在扫描附近蓝牙设备...", "正在掃描附近藍牙裝置...", "Scanning nearby devices..."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                let topDevices = Array(controller.singleDiscoveredDevices.prefix(5))
                let closestId: UUID? = (topDevices.first?.rssi ?? -999) >= -45 ? topDevices.first?.id : nil
                VStack(spacing: 4) {
                    ForEach(topDevices) { dev in
                        let isClosest = (dev.id == closestId)
                        Button {
                            editingSingleDeviceId = nil
                            controller.addSingleModeDevice(dev)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: Self.singleDeviceIconName(for: dev))
                                    .font(.system(size: 11))
                                    .foregroundStyle(isClosest ? .green : .blue)
                                    .frame(width: 16)
                                Text(dev.name)
                                    .font(.system(size: 11.5, weight: isClosest ? .semibold : .regular))
                                    .lineLimit(1)
                                if isClosest {
                                    Text(lang.t("贴近", "貼近", "Near"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.18))
                                        .foregroundStyle(.green)
                                        .clipShape(Capsule())
                                }
                                Spacer()
                                Text("\(lang.shortDistance(for: Double(dev.rssi))) · \(dev.rssi)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(isClosest ? .green : .secondary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .background(isClosest ? Color.green.opacity(0.1) : Color.primary.opacity(0.04))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isClosest ? Color.green.opacity(0.35) : Color.clear, lineWidth: 0.75)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func commitSingleRename(for id: UUID) {
        let trimmed = singleRenameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.renameSingleModeDevice(id: id, trimmed)
        editingSingleDeviceId = nil
    }

    // MARK: - Proximity & Lock Card

    private var proximityCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            toggleRow(title: lang.t("自动解锁 Mac", "自動解鎖 Mac", "Auto-Unlock Mac"), isOn: $controller.isEnabled)

            if controller.isEnabled {
                HStack(spacing: 6) {
                    Text(lang.t("靠近自动解锁（无需触碰鼠标或键盘）", "靠近自動解鎖（無需觸碰滑鼠或鍵盤）", "Unlock on approach (hands-free)"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    Toggle("", isOn: $controller.unlockOnApproach)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                HStack(spacing: 6) {
                    Text(lang.t("触碰键/鼠解锁（设备在附近时）", "觸碰鍵/鼠解鎖（裝置在附近時）", "Unlock on key/mouse (when nearby)"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    Toggle("", isOn: $controller.unlockOnInput)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(lang.t("解锁距离阈值", "解鎖距離閾值", "Unlock Threshold"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(lang.distanceText(for: controller.rssiThreshold)) (\(Int(controller.rssiThreshold.rounded())) dBm)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $controller.rssiThreshold, in: -87 ... -48)
                        .controlSize(.small)
                    HStack {
                        Text(lang.t("较远（更易解锁）", "較遠（更易解鎖）", "Farther"))
                        Spacer()
                        Text(lang.t("贴近（更安全）", "貼近（更安全）", "Closer"))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                }

                if controller.unlockOnInput {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(lang.t("手动锁屏冷却期", "手動鎖屏冷卻期", "Manual Lock Cooldown"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if controller.strictManualLock {
                                Text(lang.t("严格模式已启用", "嚴格模式已啟用", "Strict Mode On"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(uiBlue)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(uiBlue.opacity(0.12))
                                    .clipShape(Capsule())
                            } else {
                                Picker("", selection: $controller.cooldownSeconds) {
                                    Text(lang.t("3 秒", "3 秒", "3s")).tag(3.0)
                                    Text(lang.t("5 秒", "5 秒", "5s")).tag(5.0)
                                    Text(lang.t("10 秒", "10 秒", "10s")).tag(10.0)
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                        Text(controller.strictManualLock
                             ? lang.t("手动锁屏后需手输密码解锁才恢复自动解锁（可在设置中关闭）", "手動鎖屏後需手輸密碼解鎖才恢復自動解鎖（可在設定中關閉）", "Manual lock requires password to resume (configure in Settings)")
                             : lang.t("手动锁屏后暂不自动解锁，防误触", "手動鎖屏後暫不自動解鎖，防誤觸", "Skip auto-unlock right after manual lock"))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Divider().opacity(0.6)

            toggleRow(title: lang.t("离开桌边自动锁屏", "離開桌邊自動鎖屏", "Auto-Lock on Leave"), isOn: $controller.autoLockOnLeave)

            if controller.autoLockOnLeave {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(lang.t("锁屏距离阈值", "鎖屏距離閾值", "Lock Threshold"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(lang.distanceText(for: controller.lockRssiThreshold)) (\(Int(controller.lockRssiThreshold.rounded())) dBm)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $controller.lockRssiThreshold, in: -87 ... -48)
                        .controlSize(.small)
                    HStack {
                        Text(lang.t("走远才锁", "走遠才鎖", "Farther"))
                        Spacer()
                        Text(lang.t("稍离即锁", "稍離即鎖", "Closer"))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(lang.t("离开确认时长", "離開確認時長", "Leave Delay"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: $controller.autoLockDelaySeconds) {
                            Text(lang.t("3 秒", "3 秒", "3s")).tag(3.0)
                            Text(lang.t("5 秒", "5 秒", "5s")).tag(5.0)
                            Text(lang.t("10 秒", "10 秒", "10s")).tag(10.0)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                    }
                    Text(lang.t("离开或断连满此时长后锁屏，防误锁", "離開或斷線滿此時長後鎖屏，防誤鎖", "Wait this long before locking"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            if controller.hasActivePairedDevice && (controller.isEnabled || controller.autoLockOnLeave) {
                calibrationSection
            }
        }
        .cardStyle()
    }

    @ViewBuilder
    private var calibrationSection: some View {
        switch controller.calibrationPhase {
        case .idle:
            HStack {
                Text(lang.t("不确认数值？按实际站位自动采样", "不確定數值？按實際站位自動採樣", "Not sure? Auto-sample your spots"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button(lang.t("距离校准...", "距離校準...", "Calibrate...")) {
                    controller.startNearCalibration()
                }
                .controlSize(.small)
            }
            .padding(.top, 2)

        case .samplingNear(let secondsLeft):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(lang.t("第 1/2 步：请保持手机在桌边（剩余 \(secondsLeft) 秒）", "第 1/2 步：請保持手機在桌邊（剩餘 \(secondsLeft) 秒）", "Step 1/2: Keep device at desk (\(secondsLeft)s)"))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.t("取消", "取消", "Cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }
            .padding(8)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        case .waitingForFar:
            VStack(alignment: .leading, spacing: 6) {
                Text(lang.t(
                    "第 2/2 步：桌边已记录（\(controller.calibrationNearAverage ?? -52) dBm）。点击下方按钮后有 5 秒走到想锁屏的位置，完成会响提示音",
                    "第 2/2 步：桌邊已記錄（\(controller.calibrationNearAverage ?? -52) dBm）。點擊下方按鈕後有 5 秒走到想鎖屏的位置，完成會響提示音",
                    "Step 2/2: Desk saved (\(controller.calibrationNearAverage ?? -52) dBm). Click Start, then you have 5s to walk to your lock spot."
                ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    Button(lang.t("取消", "取消", "Cancel")) { controller.cancelCalibration() }
                        .controlSize(.small)
                    Button(lang.t("开始走远采样", "開始走遠採樣", "Start Away")) { controller.startFarCalibration() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(8)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        case .walkingToFar(let secondsLeft):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "figure.walk")
                        .foregroundStyle(.blue)
                        .font(.system(size: 12))
                    Text(lang.t("请拿着手机走到想锁屏的位置（\(secondsLeft) 秒后采样）", "請拿著手機走到想鎖屏的位置（\(secondsLeft) 秒後採樣）", "Walk to your lock spot (\(secondsLeft)s)..."))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.t("取消", "取消", "Cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }
            .padding(8)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        case .samplingFar(let secondsLeft):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(lang.t("请原地稍等，正在采集远端信号（剩余 \(secondsLeft) 秒）", "請原地稍等，正在採集遠端訊號（剩餘 \(secondsLeft) 秒）", "Hold still, sampling away spot (\(secondsLeft)s)..."))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.t("取消", "取消", "Cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }
            .padding(8)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                FooterIconButton(
                    systemName: "gearshape.fill",
                    tooltip: lang.t("设置", "設定", "Settings")
                ) {
                    controller.refreshSystemStatus()
                    controller.refreshAvailableShortcuts()
                    showDeletePasswordConfirm = false
                    isEditingPassword = false
                    passwordInput = ""
                    scrollSettingsToUpdate = false
                    currentPage = .settings
                }
                if controller.updater.state.availableRelease != nil {
                    Circle()
                        .fill(uiBlue)
                        .frame(width: 6, height: 6)
                        .offset(x: -2, y: 2)
                        .allowsHitTesting(false)
                }
            }

            FooterIconButton(
                systemName: "lock.fill",
                tooltip: lang.t("立即锁屏", "立即鎖屏", "Lock Screen")
            ) {
                controller.testLockNow()
            }

            FooterIconButton(
                systemName: "doc.text",
                tooltip: lang.t("运行日志", "執行日誌", "Logs")
            ) {
                reloadLogs()
                currentPage = .logs
            }

            Spacer()

            if controller.unlockStats.totalUnlocks > 0 {
                Button {
                    reloadLogs()
                    currentPage = .logs
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(lang.t(
                            "已省 \(controller.unlockStats.totalUnlocks) 次",
                            "已省 \(controller.unlockStats.totalUnlocks) 次",
                            "\(controller.unlockStats.totalUnlocks)"
                        ))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.055))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(lang.t(
                    "已自动解锁 \(controller.unlockStats.totalUnlocks) 次 · 首轮命中 \(controller.unlockStats.firstRoundHitRate)% · sudo \(controller.unlockStats.sudoUnlocks) 次（全部数据仅存于本机）",
                    "已自動解鎖 \(controller.unlockStats.totalUnlocks) 次 · 首輪命中 \(controller.unlockStats.firstRoundHitRate)% · sudo \(controller.unlockStats.sudoUnlocks) 次（全部資料僅存於本機）",
                    "\(controller.unlockStats.totalUnlocks) unlocks · \(controller.unlockStats.firstRoundHitRate)% 1st-round · \(controller.unlockStats.sudoUnlocks) sudo (local only)"
                ))
            }

            FooterIconButton(
                systemName: "power",
                tooltip: lang.t("退出 Owlock", "結束 Owlock", "Quit Owlock")
            ) {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Helpers

    private static func singleDeviceIconName(for dev: SingleModeDevice) -> String {
        let lower = dev.name.lowercased()
        if lower.contains("watch") { return "applewatch" }
        if lower.contains("airpods") || lower.contains("buds") || lower.contains("headphone") || lower.contains("耳机") { return "airpodspro" }
        if lower.contains("ipad") { return "ipad" }
        if lower.contains("iphone") || dev.isAppleDevice { return "iphone.gen3" }
        return "antenna.radiowaves.left.and.right"
    }

    private func deviceIconBadge(systemName: String, connected: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill((connected ? Color.green : Color.secondary).opacity(0.14))
                .frame(width: 28, height: 28)
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(connected ? .green : .secondary)
        }
    }

    func toggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}
