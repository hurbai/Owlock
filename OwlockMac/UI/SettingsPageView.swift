import SwiftUI

struct SettingsPageView: View {
    @ObservedObject var controller: MacAppController
    @ObservedObject var updater: MacUpdateManager
    @Binding var scrollToUpdate: Bool
    let anchoredPageHeight: CGFloat
    let onBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var updateScrollPulse = 0
    @State private var isEnteringLanPairCode = false
    @State private var selectedLanPairPeerId = ""
    @State private var lanPairCodeInput = ""

    private var lang: AppLanguage { controller.appLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                PanelNavRow(backTitle: lang.s("logs.back"), onBack: navigateBack) {
                    Text(lang.s("settings.system_preferences"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                SlimScrollView(
                    indicatorOffsetX: 6,
                    trailingInset: 2,
                    scrollToTargetID: scrollToUpdate ? "settings_bottom_anchor" : nil,
                    scrollPulse: updateScrollPulse
                ) {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 9) {
                            PasswordCardView(controller: controller)
                            smartLockCard
                            shortcutsCard
                            securityAndCollaborationCard
                            generalCard
                            UpdateCardView(
                                updater: updater,
                                lang: lang,
                                debugTraceEnabled: $controller.debugTraceEnabled
                            )
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("settings_bottom_anchor")
                    }
                }
                .frame(maxHeight: .infinity)
                .onChange(of: updater.state) { _, newState in
                    // 回到 .idle（例如“已是最新版本”4秒后自动消失）或下载进度高频刷新时绝不抢滚到底部
                    switch newState {
                    case .idle:
                        return
                    case .downloading(let progress, _) where progress > 0.01:
                        return
                    default:
                        break
                    }
                    scrollToUpdate = true
                    updateScrollPulse &+= 1
                }
            }
            .frame(height: anchoredPageHeight, alignment: .top)

            settingsFooterSection
        }
    }

    private func navigateBack() {
        updater.clearTransientStatus()
        onBack()
    }

    // MARK: - Smart Lock & Actions Card

    private var smartLockCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(lang.s("settings.smart_lock_leave_policy"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            ToggleRow(
                title: lang.s("settings.skip_lock_for_video_calls"),
                isOn: $controller.preventLockOnDisplayAssertion
            )

            ToggleRow(
                title: lang.s("settings.skip_lock_on_audio_output"),
                isOn: $controller.preventLockOnAudioPlayback
            )

            ToggleRow(
                title: lang.s("settings.pause_media_on_leave"),
                isOn: $controller.pauseMediaOnLeaveLock
            )

            HStack {
                Text(lang.s("settings.on_leave"))
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Picker("", selection: $controller.leaveAction) {
                    ForEach(LeaveAction.allCases) { option in
                        Text(option.optionTitle(in: lang)).tag(option)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }

            Divider().opacity(0.6)

            ToggleRow(
                title: lang.s("settings.quiet_hours_no_approach_wake"),
                isOn: $controller.quietHoursEnabled
            )

            if controller.quietHoursEnabled {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(lang.s("settings.window"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: $controller.quietStartHour) {
                            ForEach(0..<24, id: \.self) { hour in
                                Text(MacQuietHours.formatHour(hour)).tag(hour)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()

                        Text(lang.s("settings.to"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Picker("", selection: $controller.quietEndHour) {
                            ForEach(0..<24, id: \.self) { hour in
                                Text(MacQuietHours.formatHour(hour)).tag(hour)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                    }
                    Text(lang.s("settings.disables_approach_wake_only_keyboard"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .cardStyle()
    }

    // MARK: - Shortcuts Automation Card

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(lang.s("settings.shortcuts_automation"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    controller.refreshAvailableShortcuts()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(lang.s("settings.refresh_shortcuts"))
            }

            shortcutPickerRow(
                title: lang.s("settings.on_leave_lock"),
                selection: $controller.leaveShortcutName
            )

            shortcutPickerRow(
                title: lang.s("settings.on_unlock_return"),
                selection: $controller.returnShortcutName
            )
        }
        .cardStyle()
    }

    private func shortcutPickerRow(title: String, selection: Binding<String>) -> some View {
        let uiBlue = OwlockTheme.uiBlue(colorScheme)
        let current = selection.wrappedValue
        let options: [String] = {
            var list = controller.availableShortcuts
            if !current.isEmpty && !list.contains(current) {
                list.insert(current, at: 0)
            }
            return list
        }()

        return HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 4)
            Picker("", selection: selection) {
                Text(lang.s("settings.none")).tag("")
                ForEach(options, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 132, alignment: .trailing)

            if !current.isEmpty {
                Button {
                    controller.testShortcut(named: current)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(uiBlue)
                        .frame(width: 20, height: 20)
                        .background(uiBlue.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(lang.f("settings.test", current))
            }
        }
    }

    // MARK: - Security & Multi-Mac Card

    private var securityAndCollaborationCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(lang.s("settings.security_and_multi_mac"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 3) {
                ToggleRow(
                    title: lang.s("settings.strict_manual_lock"),
                    isOn: $controller.strictManualLock
                )
                Text(lang.s("settings.block_auto_unlock_after_manual"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 3) {
                ToggleRow(
                    title: lang.s("settings.lan_multi_mac_conflict_alert"),
                    isOn: $controller.lanConflictDetectionEnabled
                )
                Text(lang.s("settings.detect_other_macs_on_lan"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if controller.lanConflictDetectionEnabled {
                let excludedNames = controller.lanExcludedKeyWarningNames
                if !excludedNames.isEmpty {
                    let sep = (lang.resolved == .en) ? ", " : "、"
                    Text(lang.f("settings.lan_generic_or_duplicate_name_hint", excludedNames.joined(separator: sep)))
                        .font(.system(size: 10))
                        .foregroundStyle(OwlockTheme.uiOrange(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 3) {
                    ToggleRow(
                        title: lang.s("settings.same_desk_signal_sharing"),
                        isOn: $controller.lanSignalRelayEnabled
                    )
                    Text(lang.s("settings.for_macs_on_the_same"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if controller.lanSignalRelayEnabled {
                    lanPairingSection
                }
            }
        }
        .cardStyle()
    }

    private var lanPairingSection: some View {
        let uiBlue = OwlockTheme.uiBlue(colorScheme)
        let uiGreen = OwlockTheme.uiGreen(colorScheme)
        let pairedIds = Set(controller.lanPairedPeers.map { $0.id })
        let unpairedNearby = controller.lanDiscoveredPeers.filter { !pairedIds.contains($0.id) }

        return VStack(alignment: .leading, spacing: 7) {
            Divider().opacity(0.45)

            Text(lang.s("settings.lan_paired_macs_title"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            if controller.lanPairedPeers.isEmpty {
                Text(lang.s("settings.lan_no_paired_macs"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 4) {
                    ForEach(controller.lanPairedPeers) { peer in
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(uiGreen)
                            Text(peer.hostName)
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                            Spacer()
                            Button(lang.s("settings.lan_unpair")) {
                                controller.unpairLanPeer(peerId: peer.id)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.045))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }

            if let hostCode = controller.lanHostingPairingCode {
                let formatted = hostCode.count == 6
                    ? "\(hostCode.prefix(3)) \(hostCode.suffix(3))"
                    : hostCode
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(formatted)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundStyle(uiBlue)
                            .textSelection(.enabled)
                        Spacer()
                        Button(lang.s("settings.cancel")) {
                            controller.cancelLanPairingHost()
                        }
                        .controlSize(.small)
                    }
                    Text(lang.s("settings.lan_pair_code_hint"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background(uiBlue.opacity(colorScheme == .dark ? 0.14 : 0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if isEnteringLanPairCode {
                VStack(alignment: .leading, spacing: 6) {
                    if unpairedNearby.isEmpty {
                        Text(lang.s("settings.lan_no_nearby_macs"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        let effectiveTargetId = unpairedNearby.contains(where: { $0.id == selectedLanPairPeerId })
                            ? selectedLanPairPeerId
                            : (unpairedNearby.first(where: { $0.isHostingPairing })?.id ?? unpairedNearby[0].id)

                        HStack(spacing: 6) {
                            Text(lang.s("settings.lan_select_mac"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { effectiveTargetId },
                                set: { selectedLanPairPeerId = $0 }
                            )) {
                                ForEach(unpairedNearby) { peer in
                                    let suffix = peer.isHostingPairing ? " (\(lang.s("settings.lan_pair_waiting_badge")))" : ""
                                    Text("\(peer.hostName)\(suffix)").tag(peer.id)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(maxWidth: 185)
                        }

                        HStack(spacing: 6) {
                            TextField(lang.s("settings.lan_pair_code_placeholder"), text: $lanPairCodeInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .controlSize(.small)
                                .onSubmit {
                                    submitLanPair(targetId: effectiveTargetId)
                                }

                            Button(lang.s("settings.lan_pair_submit")) {
                                submitLanPair(targetId: effectiveTargetId)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(controller.lanPairingBusy || LanPairingCrypto.normalizeCode(lanPairCodeInput).count != 6)
                        }
                    }

                    HStack {
                        Spacer()
                        Button(lang.s("settings.cancel")) {
                            isEnteringLanPairCode = false
                            lanPairCodeInput = ""
                            controller.lanPairingFeedbackText = nil
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(8)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                HStack(spacing: 6) {
                    Button(lang.s("settings.lan_show_pair_code")) {
                        isEnteringLanPairCode = false
                        controller.startLanPairingHost()
                    }
                    .controlSize(.small)

                    Button(lang.s("settings.lan_enter_pair_code")) {
                        controller.cancelLanPairingHost()
                        controller.lanPairingFeedbackText = nil
                        lanPairCodeInput = ""
                        selectedLanPairPeerId = unpairedNearby.first(where: { $0.isHostingPairing })?.id
                            ?? unpairedNearby.first?.id ?? ""
                        isEnteringLanPairCode = true
                    }
                    .controlSize(.small)
                }
            }

            if let feedback = controller.lanPairingFeedbackText, !feedback.isEmpty {
                Text(feedback)
                    .font(.system(size: 10))
                    .foregroundStyle(controller.lanPairingFeedbackIsError ? Color.red : uiGreen)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func submitLanPair(targetId: String) {
        let code = LanPairingCrypto.normalizeCode(lanPairCodeInput)
        guard code.count == 6 else { return }
        controller.submitLanPairingCode(peerId: targetId, code: code) {
            isEnteringLanPairCode = false
            lanPairCodeInput = ""
        }
    }

    // MARK: - General Card

    private var generalCard: some View {
        let uiBlue = OwlockTheme.uiBlue(colorScheme)

        return VStack(alignment: .leading, spacing: 9) {
            Text(lang.s("settings.general"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            ToggleRow(
                title: lang.s("settings.launch_at_login"),
                isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                )
            )

            HStack {
                Text(lang.s("settings.appearance"))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    ForEach(AppAppearance.allCases) { option in
                        let selected = (controller.appAppearance == option)
                        Button {
                            controller.appAppearance = option
                        } label: {
                            HStack(spacing: 4) {
                                ZStack {
                                    Circle()
                                        .fill(
                                            selected
                                                ? uiBlue
                                                : (colorScheme == .dark ? Color.white.opacity(0.20) : Color.primary.opacity(0.14))
                                        )
                                        .frame(width: 13, height: 13)
                                    if selected {
                                        Circle()
                                            .fill(Color.white)
                                            .frame(width: 5, height: 5)
                                    }
                                }
                                .compositingGroup()
                                Text(option.optionTitle(in: lang))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(selected ? .primary : .secondary)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Text(lang.s("settings.language"))
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Picker("", selection: $controller.appLanguage) {
                    ForEach(AppLanguage.allCases) { option in
                        Text(option.optionTitle(in: lang)).tag(option)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
        }
        .cardStyle()
    }

    // MARK: - Footer

    private var settingsFooterSection: some View {
        HStack(spacing: 6) {
            FooterIconButton(
                systemName: "chevron.left",
                tooltip: lang.s("logs.back_2"),
                action: navigateBack
            )

            Spacer()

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

// MARK: - Hidden Debug Trace Tap Trigger

struct DebugTapTrigger: Equatable {
    let requiredTaps: Int
    let maxInterval: TimeInterval
    private(set) var tapCount: Int = 0
    private(set) var lastTapDate: Date?

    init(requiredTaps: Int = 5, maxInterval: TimeInterval = 2.5) {
        self.requiredTaps = max(1, requiredTaps)
        self.maxInterval = maxInterval
    }

    @discardableResult
    mutating func recordTap(at now: Date = Date()) -> Bool {
        if let last = lastTapDate {
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0, elapsed <= maxInterval {
                tapCount += 1
            } else {
                tapCount = 1
            }
        } else {
            tapCount = 1
        }
        lastTapDate = now

        if tapCount >= requiredTaps {
            reset()
            return true
        }
        return false
    }

    mutating func reset() {
        tapCount = 0
        lastTapDate = nil
    }
}

// MARK: - Update & About Card

struct UpdateCardView: View {
    @ObservedObject var updater: MacUpdateManager
    let lang: AppLanguage
    @Binding var debugTraceEnabled: Bool
    @Environment(\.colorScheme) private var colorScheme

    @State private var debugTapTrigger = DebugTapTrigger()
    @State private var debugToastEnabled: Bool?
    @State private var debugToastDismissTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(lang.s("settings.about"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("MIT License")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                Text(lang.s("settings.version"))
                    .font(.system(size: 12.5, weight: .medium))
                Button {
                    handleVersionPillTap()
                } label: {
                    HStack(spacing: 4) {
                        if debugTraceEnabled {
                            Circle()
                                .fill(OwlockTheme.uiOrange(colorScheme))
                                .frame(width: 4.5, height: 4.5)
                        }
                        Text("v\(updater.currentVersion)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, debugTraceEnabled ? 6 : 5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    Task {
                        await updater.checkForUpdates(silent: false, language: lang)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if updater.isChecking {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                        }
                        Text(lang.s("settings.check"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .controlSize(.mini)
                .disabled(updater.isChecking || updater.state.isBusy)
            }

            if let toastEnabled = debugToastEnabled {
                HStack(spacing: 5) {
                    Image(systemName: toastEnabled ? "ant.fill" : "ant")
                        .font(.system(size: 10))
                        .foregroundStyle(toastEnabled ? OwlockTheme.uiOrange(colorScheme) : .secondary)
                    Text(lang.s(toastEnabled ? "settings.debug_trace_enabled" : "settings.debug_trace_disabled"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(toastEnabled ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (toastEnabled ? OwlockTheme.uiOrange(colorScheme) : Color.primary)
                        .opacity(colorScheme == .dark ? 0.14 : 0.08)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .transition(.opacity)
            }

            updateStatusContent

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 3) {
                ToggleRow(
                    title: lang.s("settings.auto_check_updates"),
                    isOn: $updater.autoCheckEnabled
                )
                Text(lang.s("settings.checks_at_most_once_per"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.6)

            HStack(spacing: 12) {
                aboutLinkButton(
                    title: "GitHub",
                    urlString: "https://github.com/\(MacUpdateManager.githubRepo)"
                )
                aboutLinkButton(
                    title: lang.s("settings.changelog"),
                    urlString: "https://github.com/\(MacUpdateManager.githubRepo)/blob/main/CHANGELOG.md"
                )
                aboutLinkButton(
                    title: lang.s("settings.issues"),
                    urlString: "https://github.com/\(MacUpdateManager.githubRepo)/issues"
                )
                Spacer()
            }
        }
        .cardStyle()
        .onDisappear {
            debugToastDismissTask?.cancel()
            debugToastDismissTask = nil
            debugToastEnabled = nil
            debugTapTrigger.reset()
        }
    }

    private func handleVersionPillTap() {
        guard debugTapTrigger.recordTap() else { return }
        let newValue = !debugTraceEnabled
        debugTraceEnabled = newValue
        debugToastDismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            debugToastEnabled = newValue
        }
        debugToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                debugToastEnabled = nil
            }
        }
    }

    private func aboutLinkButton(title: String, urlString: String) -> some View {
        Button {
            if let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(spacing: 2.5) {
                Text(title)
                    .font(.system(size: 11))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var updateStatusContent: some View {
        let uiGreen = OwlockTheme.uiGreen(colorScheme)
        let uiOrange = OwlockTheme.uiOrange(colorScheme)
        let uiBlue = OwlockTheme.uiBlue(colorScheme)

        switch updater.state {
        case .idle:
            if let last = updater.lastCheckedAt {
                HStack(spacing: 4) {
                    Text(lang.s("settings.last_checked"))
                    Text(last, style: .relative)
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(lang.s("settings.checking_github_releases"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .upToDate(let latest):
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(uiGreen)
                Text(lang.f("settings.you_re_up_to_date", latest))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(lang.f("settings.new_version_v", release.version))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(uiBlue)
                    Spacer()
                    Button(lang.s("settings.notes")) {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                }

                if !release.notes.isEmpty {
                    Text(release.notes)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    if release.packageAsset != nil {
                        Button {
                            Task {
                                await updater.installAvailableUpdate(language: lang)
                            }
                        } label: {
                            Text(lang.s("settings.update_restart"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(uiBlue)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            NSWorkspace.shared.open(release.htmlURL)
                        } label: {
                            Text(lang.s("settings.download_on_github"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(uiBlue)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(8)
            .background(uiBlue.opacity(colorScheme == .dark ? 0.14 : 0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .downloading(let progress, let release):
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(lang.f("settings.downloading_v", release.version, String(Int(progress * 100))))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(lang.s("settings.cancel")) {
                        updater.cancelDownload()
                    }
                    .controlSize(.mini)
                }
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
        case .verifying(let release):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(lang.f("settings.verifying_v", release.version))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .signing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(lang.s("settings.re_signing_with_local_cert"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .installing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(lang.s("settings.installing_and_restarting"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 5) {
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(uiOrange)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(lang.s("settings.retry")) {
                        Task {
                            await updater.checkForUpdates(silent: false, language: lang)
                        }
                    }
                    .controlSize(.mini)
                    Button(lang.s("settings.open_releases")) {
                        NSWorkspace.shared.open(updater.releasesPageURL)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                }
            }
        }
    }
}
