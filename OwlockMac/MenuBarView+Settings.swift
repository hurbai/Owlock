import SwiftUI

extension MenuBarView {

    var settingsNavRow: some View {
        HStack {
            Button {
                showDeletePasswordConfirm = false
                isEditingPassword = false
                passwordInput = ""
                currentPage = .main
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(lang.s("logs.back"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(uiBlue)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer()

            Text(lang.s("settings.system_preferences"))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 3)
        .padding(.top, 1)
    }

    // MARK: - Password Card

    var passwordCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            // 第一行：辅助功能权限
            HStack(spacing: 8) {
                Text(lang.s("settings.accessibility"))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: 4)

                if controller.isAccessibilityGranted {
                    Button {
                        MacUnlocker.openAccessibilitySettings()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                            Text(lang.s("settings.granted"))
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .fixedSize()
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .opacity(0.75)
                        }
                        .foregroundStyle(uiGreen)
                        .compositingGroup()
                    }
                    .buttonStyle(.plain)
                    .help(lang.s("settings.open_accessibility_settings"))
                } else {
                    Button {
                        MacUnlocker.openAccessibilitySettings()
                    } label: {
                        Text(lang.s("settings.grant"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(uiOrangeButtonFill)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider().opacity(0.6)

            // 第二行：本机钥匙串开机密码（已保存时默认收起输入框，点击「更新」才展开）
            HStack(spacing: 4) {
                Text(lang.s("settings.password"))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: 2)

                if controller.hasPassword {
                    Button(isEditingPassword ? lang.s("settings.cancel") : lang.s("settings.update")) {
                        showDeletePasswordConfirm = false
                        passwordInput = ""
                        isEditingPassword.toggle()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help(lang.s("settings.re_enter_password"))

                    Button(lang.s("settings.delete")) {
                        isEditingPassword = false
                        passwordInput = ""
                        showDeletePasswordConfirm.toggle()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help(lang.s("settings.remove_saved_password"))

                    HStack(spacing: 2.5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                        Text(lang.s("settings.saved"))
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                        Image(systemName: "key.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .opacity(0.75)
                    }
                    .foregroundStyle(uiGreen)
                    .compositingGroup()
                    .help(lang.s("settings.encrypted_locally_in_keychain"))
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11))
                        Text(lang.s("settings.not_set"))
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(uiOrange)
                    .compositingGroup()
                }
            }

            if !controller.hasPassword || isEditingPassword {
                HStack(spacing: 6) {
                    SecureField(
                        lang.s("settings.current_mac_login_password"),
                        text: $passwordInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        guard !passwordInput.isEmpty else { return }
                        controller.savePassword(passwordInput)
                        passwordInput = ""
                        isEditingPassword = false
                        showDeletePasswordConfirm = false
                    }

                    Button(lang.s("settings.save")) {
                        guard !passwordInput.isEmpty else { return }
                        controller.savePassword(passwordInput)
                        passwordInput = ""
                        isEditingPassword = false
                        showDeletePasswordConfirm = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(passwordInput.isEmpty)
                }

                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 10))
                        .padding(.top, 1)
                    Text(lang.s("settings.for_auto_unlock_only_never"))
                        .font(.system(size: 10))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.tertiary)
            }

            if showDeletePasswordConfirm && controller.hasPassword {
                VStack(alignment: .leading, spacing: 6) {
                    Text(lang.s("settings.remove_login_password_from_keychain"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Spacer()
                        Button(lang.s("settings.cancel")) {
                            showDeletePasswordConfirm = false
                        }
                        .controlSize(.small)
                        destructivePillButton(lang.s("settings.delete_2")) {
                            showDeletePasswordConfirm = false
                            controller.deletePassword()
                            passwordInput = ""
                        }
                    }
                }
                .padding(8)
                .background(Color.red.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.2), lineWidth: 0.75)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .cardStyle()
    }

    // MARK: - Smart Lock & Actions Card

    var smartLockCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(lang.s("settings.smart_lock_leave_policy"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            toggleRow(
                title: lang.s("settings.skip_lock_for_video_calls"),
                isOn: $controller.preventLockOnDisplayAssertion
            )

            toggleRow(
                title: lang.s("settings.skip_lock_on_audio_output"),
                isOn: $controller.preventLockOnAudioPlayback
            )

            toggleRow(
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

            toggleRow(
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

    var shortcutsCard: some View {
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
                .help(lang.f("settings.test", String(describing: current)))
            }
        }
    }

    // MARK: - Security & Multi-Mac Card

    var securityAndCollaborationCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(lang.s("settings.security_and_multi_mac"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 3) {
                toggleRow(
                    title: lang.s("settings.strict_manual_lock"),
                    isOn: $controller.strictManualLock
                )
                Text(lang.s("settings.block_auto_unlock_after_manual"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.6)

            toggleRow(title: lang.s("settings.passwordless_sudo"), isOn: $controller.sudoUnlockEnabled)

            if controller.sudoUnlockEnabled && !controller.isSudoPamInstalled {
                HStack(spacing: 6) {
                    Text(lang.s("settings.run_pam_install_script_once"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(lang.s("settings.copy")) {
                        let cmd = controller.installSudoPamCommand
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        controller.setStatusMessage(key: "settings.pam_install_command_copied")
                    }
                    .controlSize(.mini)
                }
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 3) {
                toggleRow(
                    title: lang.s("settings.lan_multi_mac_conflict_alert"),
                    isOn: $controller.lanConflictDetectionEnabled
                )
                Text(lang.s("settings.detect_other_macs_on_lan"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if controller.lanConflictDetectionEnabled {
                VStack(alignment: .leading, spacing: 3) {
                    toggleRow(
                        title: lang.s("settings.same_desk_signal_sharing"),
                        isOn: $controller.lanSignalRelayEnabled
                    )
                    Text(lang.s("settings.for_macs_on_the_same"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .cardStyle()
    }

    // MARK: - General Card

    var generalCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(lang.s("settings.general"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            toggleRow(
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

    var updateCard: some View {
        let updater = controller.updater
        return VStack(alignment: .leading, spacing: 9) {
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
                Text("v\(updater.currentVersion)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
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

            updateStatusContent(updater: updater)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 3) {
                toggleRow(
                    title: lang.s("settings.auto_check_updates"),
                    isOn: Binding(
                        get: { updater.autoCheckEnabled },
                        set: { updater.autoCheckEnabled = $0 }
                    )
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
    private func updateStatusContent(updater: MacUpdateManager) -> some View {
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
                Text(lang.f("settings.you_re_up_to_date", String(describing: latest)))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(lang.f("settings.new_version_v", String(describing: release.version)))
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
                    Text(lang.f("settings.downloading_v", String(describing: release.version), String(describing: Int(progress * 100))))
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
                Text(lang.f("settings.verifying_v", String(describing: release.version)))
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

    var settingsFooterSection: some View {
        HStack(spacing: 6) {
            FooterIconButton(
                systemName: "chevron.left",
                tooltip: lang.s("logs.back_2")
            ) {
                showDeletePasswordConfirm = false
                isEditingPassword = false
                passwordInput = ""
                controller.updater.clearTransientStatus()
                currentPage = .main
            }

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
