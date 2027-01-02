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
    @ObservedObject var updater: MacUpdateManager
    @Environment(\.colorScheme) private var colorScheme
    @State private var currentPage: PanelPage = .main
    @State private var anchoredPageHeight: CGFloat = OwlockPanelMetrics.defaultAnchoredHeight
    @State private var scrollSettingsToUpdate = false
    @State private var showSignalChart = true

    init(controller: MacAppController) {
        self.controller = controller
        self.updater = controller.updater
    }

    private var lang: AppLanguage { controller.appLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            switch currentPage {
            case .settings:
                SettingsPageView(
                    controller: controller,
                    updater: updater,
                    scrollToUpdate: $scrollSettingsToUpdate,
                    anchoredPageHeight: anchoredPageHeight,
                    onBack: {
                        scrollSettingsToUpdate = false
                        currentPage = .main
                    }
                )
            case .logs:
                LogsPageView(
                    controller: controller,
                    anchoredPageHeight: anchoredPageHeight,
                    onBack: {
                        currentPage = .main
                    }
                )
            case .main:
                VStack(alignment: .leading, spacing: 10) {
                    if controller.isPaused {
                        ActionBannerView(
                            iconName: "pause.circle.fill",
                            title: lang.s("main.paused"),
                            subtitle: controller.pauseStatusDetail,
                            actionTitle: lang.s("main.resume"),
                            action: { controller.resumeAutomation() }
                        )
                    }

                    // 缺少密码时 PasswordCardView 已在主面板内展示「辅助功能 + 授权」行，避免上下堆叠两条重复授权提示
                    if !controller.isAccessibilityGranted && controller.hasPassword {
                        ActionBannerView(
                            iconName: "exclamationmark.triangle.fill",
                            title: lang.s("main.accessibility_required"),
                            subtitle: lang.s("main.needed_to_enter_password_on"),
                            actionTitle: lang.s("settings.grant"),
                            action: { MacUnlocker.openAccessibilitySettings() }
                        )
                    }

                    if updater.hasUnseenAvailableUpdate,
                       case .available(let release) = updater.state {
                        updateBanner(release: release)
                    }

                    if !controller.hasPassword {
                        PasswordCardView(controller: controller)
                    }

                    if let conflict = LanConflictBannerView.visibleConflict(for: controller) {
                        LanConflictBannerView(
                            controller: controller,
                            conflict: conflict,
                            onOpenSettings: { openSettings(scrollToUpdate: false) }
                        )
                    }

                    DeviceCardView(controller: controller, showSignalChart: showSignalChart)
                    ProximityCardView(controller: controller)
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
        .frame(width: OwlockPanelMetrics.width)
        .preferredColorScheme(controller.appAppearance.preferredColorScheme)
        .onReceive(NotificationCenter.default.publisher(for: .owlockPanelDidClose)) { _ in
            currentPage = .main
            scrollSettingsToUpdate = false
            updater.clearTransientStatus()
        }
    }

    private func openSettings(scrollToUpdate: Bool) {
        controller.refreshSystemStatus()
        controller.refreshAvailableShortcuts()
        scrollSettingsToUpdate = scrollToUpdate
        currentPage = .settings
    }

    private func updateAnchoredHeight(_ height: CGFloat) {
        guard height > 100 else { return }
        let measured = min(
            OwlockPanelMetrics.maxAnchoredHeight,
            max(OwlockPanelMetrics.minAnchoredHeight, height.rounded())
        )
        if abs(measured - anchoredPageHeight) >= 1 {
            anchoredPageHeight = measured
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        let uiGreen = OwlockTheme.uiGreen(colorScheme)
        let uiOrange = OwlockTheme.uiOrange(colorScheme)

        return HStack(spacing: 10) {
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
        let uiOrange = OwlockTheme.uiOrange(colorScheme)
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

    private var statusColor: Color {
        if controller.isPaused { return OwlockTheme.uiOrange(colorScheme) }
        if !controller.isEnabled { return .secondary }
        if controller.isPhoneConnected && controller.hasActivePairedDevice {
            return inRange ? OwlockTheme.uiGreen(colorScheme) : OwlockTheme.uiOrange(colorScheme)
        }
        return OwlockTheme.uiBlue(colorScheme)
    }

    private var inRange: Bool {
        guard let rssi = controller.currentRSSI else { return false }
        return Double(rssi) >= controller.rssiThreshold
    }

    // MARK: - Update Banner

    private func updateBanner(release: MacUpdateManager.ReleaseInfo) -> some View {
        let uiBlue = OwlockTheme.uiBlue(colorScheme)
        return HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(uiBlue)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(lang.f("main.update_available_v", release.version))
                    .font(.system(size: 12, weight: .semibold))
                Text(lang.s("main.one_click_update_preserving_permissions"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button {
                openSettings(scrollToUpdate: true)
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
                updater.dismissedBannerVersion = release.version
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

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                FooterIconButton(
                    systemName: "gearshape.fill",
                    tooltip: lang.s("main.settings")
                ) {
                    openSettings(scrollToUpdate: false)
                }
                if updater.state.availableRelease != nil {
                    Circle()
                        .fill(OwlockTheme.uiBlue(colorScheme))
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
                currentPage = .logs
            }

            Spacer()

            if controller.unlockStats.totalUnlocks > 0 {
                Button {
                    currentPage = .logs
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(lang.f("main.text", String(controller.unlockStats.totalUnlocks)))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.055))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(lang.f(
                    "main.unlocks_1st_round_local",
                    String(controller.unlockStats.totalUnlocks),
                    String(controller.unlockStats.firstRoundHitRate),
                    String(controller.unlockStats.autoLocks)
                ))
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
}
