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
                                securityAndCollaborationCard
                                generalCard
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
                              ? lang.s("main.hide_60s_signal_chart")
                              : lang.s("main.show_60s_signal_chart"))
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
            .help(lang.s("main.resume_auto_lock_unlock"))
        } else {
            Menu {
                Button(lang.s("main.pause_30_min")) { controller.pauseAutomation(minutes: 30) }
                Button(lang.s("main.pause_60_min")) { controller.pauseAutomation(minutes: 60) }
                Divider()
                Button(lang.s("main.until_next_lock")) { controller.pauseUntilNextLockScreen() }
                Button(lang.s("main.until_resumed")) { controller.pauseAutomation(minutes: nil) }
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
            .help(lang.s("main.temporarily_pause"))
        }
    }

    private var pausedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(uiOrange)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(lang.s("main.paused"))
                    .font(.system(size: 12, weight: .semibold))
                Text(controller.pauseStatusDetail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.resumeAutomation()
            } label: {
                Text(lang.s("main.resume"))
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
        // 若双方均已开启同局域网共享，始终以柔和蓝条展示共享状态；否则按用户是否点过忽略过滤冲突提醒
        if let paired = controller.lanConflicts.first(where: { $0.isActivelyRelaying || (controller.lanSignalRelayEnabled && $0.peerRelayEnabled) }) {
            return paired
        }
        return controller.lanConflicts.first { notice in
            controller.dismissedLanConflictSignature != notice.signature
        }
    }

    private func lanConflictBanner(_ conflict: MacLanCoordinator.ConflictNotice) -> some View {
        let deviceLabel = conflict.deviceNames.joined(separator: "、")
        let bothRelayEnabled = controller.lanSignalRelayEnabled && conflict.peerRelayEnabled
        let isRelayActive = bothRelayEnabled || conflict.isActivelyRelaying || controller.activeLanRelayPeerName == conflict.peerHostName
        let waitingPeerRelay = controller.lanSignalRelayEnabled && !conflict.peerRelayEnabled
        let tint: Color = isRelayActive ? uiBlue : uiOrange

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isRelayActive ? "wifi.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(tint)
                .font(.system(size: 13.5))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if isRelayActive {
                    Text(lang.s("main.lan_desk_collaboration_active"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(lang.f("main.sharing_signal_with", String(describing: conflict.peerHostName), String(describing: deviceLabel)))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    if conflict.peerHoldingActiveBLE {
                        Text(lang.s("main.another_mac_is_connected"))
                            .font(.system(size: 11.5, weight: .semibold))
                    } else {
                        Text(lang.s("main.shared_device_detected_on_lan"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }

                    Text(waitingPeerRelay
                         ? lang.f("main.also_enable_same_desk_signal", String(describing: conflict.peerHostName), String(describing: deviceLabel))
                         : (conflict.peerHoldingActiveBLE
                            ? lang.f("main.on_lan_is_connected_to", String(describing: conflict.peerHostName), String(describing: deviceLabel))
                            : lang.f("main.on_lan_also_bound", String(describing: conflict.peerHostName), String(describing: deviceLabel))))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if !controller.lanSignalRelayEnabled {
                        HStack(spacing: 6) {
                            Button {
                                controller.enableLanSignalRelayFromBanner()
                            } label: {
                                Text(lang.s("main.enable_desk_sync"))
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
                .help(lang.s("main.dismiss_for_now"))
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
                Text(lang.s("main.accessibility_required"))
                    .font(.system(size: 12, weight: .semibold))
                Text(lang.s("main.needed_to_enter_password_on"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                MacUnlocker.openAccessibilitySettings()
            } label: {
                Text(lang.s("settings.grant"))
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
                Text(lang.f("main.update_available_v", String(describing: release.version)))
                .font(.system(size: 12, weight: .semibold))
                Text(lang.s("main.one_click_update_preserving_permissions"))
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
                Text(lang.s("main.update"))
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
            .help(lang.s("main.dismiss"))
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
                                    Text(lang.f("main.connected_dbm", String(describing: lang.shortDistance(for: Double(rssi))), String(describing: rssi)))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                } else {
                                    Text(lang.s("main.scanning_waiting"))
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
                            .help(lang.s("main.rename_device"))

                            if controller.singleModeDevices.count == 1 {
                                Button(lang.s("main.change")) {
                                    editingSingleDeviceId = nil
                                    controller.unbindSingleModeDevice()
                                }
                                .controlSize(.small)
                                .fixedSize()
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
                                .help(lang.s("main.remove_key"))
                            }
                        }

                        if editingSingleDeviceId == dev.id {
                            HStack(spacing: 6) {
                                TextField(lang.s("main.e_g_iphone_15_pro"), text: $singleRenameInput)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .onSubmit { commitSingleRename(for: dev.id) }
                                Button(lang.s("settings.save")) {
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
                    Text(lang.s("main.multi_key_active_any_key"))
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
                            Text(lang.f("main.add_backup_key_up_to", String(describing: MacAppController.maxSingleModeDevices)))
                            .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.045))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(lang.s("main.bind_apple_watch_or_backup"))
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
                     ? lang.s("main.select_backup_key")
                     : lang.s("main.select_a_nearby_device"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    deviceFilterSegment(
                        title: lang.s("main.phones_watches"),
                        selected: controller.singleFilterPhonesAndWatchesOnly
                    ) {
                        controller.singleFilterPhonesAndWatchesOnly = true
                    }
                    .help(lang.s("main.click_to_show_phones_watches"))

                    deviceFilterSegment(
                        title: lang.s("main.show_all"),
                        selected: !controller.singleFilterPhonesAndWatchesOnly
                    ) {
                        controller.singleFilterPhonesAndWatchesOnly = false
                    }
                    .help(lang.s("main.click_to_show_all_nearby"))
                }
                .padding(2)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))

                if isBackupPicker {
                    Button(lang.s("settings.cancel")) {
                        controller.cancelAddingSingleDevice()
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            if !isBackupPicker {
                Text(lang.s("main.tip_hold_your_device_close"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            if controller.singleDiscoveredDevices.isEmpty {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(lang.s("status.scanning_nearby_devices"))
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
                                    Text(lang.s("main.near"))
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

    private func deviceFilterSegment(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? .primary : .secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Group {
                        if selected {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color(nsColor: .controlBackgroundColor))
                        }
                    }
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
            toggleRow(title: lang.s("main.auto_unlock_mac"), isOn: $controller.isEnabled)

            if controller.isEnabled {
                HStack(spacing: 6) {
                    Text(lang.s("main.unlock_on_approach_hands_free"))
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
                    Text(lang.s("main.unlock_on_key_mouse_when"))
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
                        Text(lang.s("main.unlock_threshold"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(lang.distanceText(for: controller.rssiThreshold)) (\(Int(controller.rssiThreshold.rounded())) dBm)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { controller.rssiThreshold },
                            set: { controller.rssiThreshold = $0.rounded() }
                        ),
                        in: OwlockDefaults.minRssiThreshold ... OwlockDefaults.maxRssiThreshold
                    )
                        .controlSize(.small)
                    HStack {
                        Text(lang.s("main.farther"))
                        Spacer()
                        Text(lang.s("main.closer"))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                }

                if controller.unlockOnInput {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(lang.s("main.manual_lock_cooldown"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if controller.strictManualLock {
                                Text(lang.s("main.strict_mode_on"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(uiBlue)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(uiBlue.opacity(0.12))
                                    .clipShape(Capsule())
                            } else {
                                Picker("", selection: $controller.cooldownSeconds) {
                                    Text(lang.s("main.3s")).tag(3.0)
                                    Text(lang.s("main.5s")).tag(5.0)
                                    Text(lang.s("main.10s")).tag(10.0)
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                        Text(controller.strictManualLock
                             ? lang.s("main.manual_lock_requires_password_to")
                             : lang.s("main.skip_auto_unlock_right_after"))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Divider().opacity(0.6)

            toggleRow(title: lang.s("main.auto_lock_on_leave"), isOn: $controller.autoLockOnLeave)

            if controller.autoLockOnLeave {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(lang.s("main.lock_threshold"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(lang.distanceText(for: controller.lockRssiThreshold)) (\(Int(controller.lockRssiThreshold.rounded())) dBm)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { controller.lockRssiThreshold },
                            set: { controller.lockRssiThreshold = $0.rounded() }
                        ),
                        in: OwlockDefaults.minRssiThreshold ... OwlockDefaults.maxRssiThreshold
                    )
                        .controlSize(.small)
                    HStack {
                        Text(lang.s("main.farther_2"))
                        Spacer()
                        Text(lang.s("main.closer_2"))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                }

                if controller.isEnabled {
                    let gap = Int((controller.rssiThreshold - controller.lockRssiThreshold).rounded())
                    if gap < OwlockDefaults.narrowThresholdGapWarning {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                            Text(gap <= 0
                                 ? lang.s("main.threshold_gap_inverted")
                                 : lang.f("main.threshold_gap_narrow", String(gap)))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(lang.s("main.threshold_gap_fix")) {
                                controller.applyRecommendedThresholdGap()
                            }
                            .controlSize(.mini)
                            .fixedSize()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.orange.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(lang.s("main.leave_delay"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: $controller.autoLockDelaySeconds) {
                            Text(lang.s("main.3s")).tag(3.0)
                            Text(lang.s("main.5s")).tag(5.0)
                            Text(lang.s("main.10s")).tag(10.0)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                    }
                    Text(lang.s("main.wait_this_long_before_locking"))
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
                Text(lang.s("main.not_sure_auto_sample_your"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button(lang.s("main.calibrate")) {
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
                    Text(lang.f("main.step_1_2_keep_device", String(describing: secondsLeft)))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }
            .padding(8)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        case .waitingForFar:
            VStack(alignment: .leading, spacing: 6) {
                Text(lang.f("main.step_2_2_desk_saved", String(describing: controller.calibrationNearAverage ?? -52)))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
                        .controlSize(.small)
                    Button(lang.s("main.start_away")) { controller.startFarCalibration() }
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
                    Text(lang.f("main.walk_to_your_lock_spot", String(describing: secondsLeft)))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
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
                    Text(lang.f("main.hold_still_sampling_away_spot", String(describing: secondsLeft)))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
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
                    tooltip: lang.s("main.settings")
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
                tooltip: lang.s("main.lock_screen")
            ) {
                controller.testLockNow()
            }

            FooterIconButton(
                systemName: "doc.text",
                tooltip: lang.s("main.logs")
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
                        Text(lang.f("main.text", String(describing: controller.unlockStats.totalUnlocks)))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.055))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(lang.f("main.unlocks_1st_round_sudo_local", String(describing: controller.unlockStats.totalUnlocks), String(describing: controller.unlockStats.firstRoundHitRate), String(describing: controller.unlockStats.sudoUnlocks)))
            }

            FooterIconButton(
                systemName: "power",
                tooltip: lang.s("logs.quit_owlock")
            ) {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Helpers

    private static func singleDeviceIconName(for dev: SingleModeDevice) -> String {
        if let model = dev.hardwareModel?.lowercased(), !model.isEmpty {
            // 兼容 Apple Silicon 统一编号（Mac13/14/15/16,x）与 Intel/M1 旧命名
            let macMiniModels: Set<String> = ["mac14,3", "mac14,12", "mac16,10", "mac16,11"]
            let macStudioModels: Set<String> = ["mac13,1", "mac13,2", "mac14,13", "mac14,14", "mac15,14", "mac16,9"]
            let desktopMacModels: Set<String> = ["mac14,8", "mac15,4", "mac15,5", "mac16,2", "mac16,3"]
            if model.hasPrefix("macmini") || macMiniModels.contains(model) { return "macmini" }
            if model.hasPrefix("macstudio") || macStudioModels.contains(model) { return "macstudio" }
            if model.hasPrefix("imac") || model.hasPrefix("macpro") || desktopMacModels.contains(model) { return "desktopcomputer" }
            if model.hasPrefix("macbook") || model.hasPrefix("mac") { return "laptopcomputer" }
            if model.hasPrefix("watch") { return "applewatch" }
            if model.hasPrefix("ipad") { return "ipad" }
            if model.hasPrefix("iphone") { return "iphone.gen3" }
            if model.hasPrefix("appletv") { return "tv" }
            if model.hasPrefix("audioaccessory") { return "homepod" }
        }
        let lower = dev.name.lowercased()
        if lower.contains("mac mini") || lower.contains("mac-mini") || lower.contains("macmini") { return "macmini" }
        if lower.contains("mac studio") || lower.contains("mac-studio") { return "macstudio" }
        if lower.contains("imac") || lower.contains("mac pro") || lower.contains("desktop") || lower.contains("台式") { return "desktopcomputer" }
        if dev.isComputer == true
            || lower.contains("macbook")
            || lower.contains("'s mac")
            || lower.contains("的mac")
            || lower.contains("的 mac")
            || lower.contains("laptop")
            || lower.contains("notebook")
            || lower.contains("thinkpad")
            || lower.contains("matebook")
            || lower.contains("surface")
            || lower.contains("电脑")
            || lower.contains("電腦")
            || lower.contains("笔记本")
            || lower.contains("筆記本") {
            return "laptopcomputer"
        }
        if lower.contains("watch") || lower.contains("手表") || lower.contains("手錶") || lower.contains("手环") || lower.contains("手環") || lower.contains("band") || lower.contains("garmin") || lower.contains("amazfit") || lower.contains("fitbit") || lower.contains("coros") || lower.contains("suunto") {
            return "applewatch"
        }
        if lower.contains("airpods") { return "airpodspro" }
        if lower.contains("beats") || lower.contains("sony wh") || lower.contains("headphone") || lower.contains("头戴") || lower.contains("頭戴") { return "headphones" }
        if lower.contains("buds") || lower.contains("sony wf") || lower.contains("earbud") || lower.contains("耳机") || lower.contains("耳機") { return "airpodspro" }
        if lower.contains("ipad") { return "ipad" }
        if lower.contains("keyboard") || lower.contains("键盘") || lower.contains("鍵盤") || lower.contains("hhkb") || lower.contains("keychron") || lower.contains("mx keys") || lower.contains("filco") { return "keyboard" }
        if lower.contains("mouse") || lower.contains("鼠标") || lower.contains("滑鼠") || lower.contains("trackpad") || lower.contains("触控板") || lower.contains("觸控板") || lower.contains("mx master") || lower.contains("mx anywhere") || lower.contains("triathlon") || lower.contains("logi m") { return "computermouse" }
        if lower.contains("homepod") { return "homepod" }
        if lower.contains("speaker") || lower.contains("音箱") || lower.contains("soundlink") || lower.contains("jbl") || lower.contains("marshall") || lower.contains("bose") { return "hifispeaker" }
        if lower.contains("apple tv") || lower.contains("电视") || lower.contains("電視") { return "tv" }
        let phoneKeywords = [
            "iphone", "phone", "手机", "手機", "galaxy", "pixel", "xiaomi", "redmi",
            "huawei", "honor", "oppo", "vivo", "oneplus", "realme", "iqoo", "meizu",
            "nothing", "xperia"
        ]
        if phoneKeywords.contains(where: { lower.contains($0) }) || dev.isAppleDevice {
            return "iphone.gen3"
        }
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
