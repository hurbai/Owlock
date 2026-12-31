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
                    Text(lang.t("返回", "返回", "Back"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(uiBlue)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer()

            Text(lang.t("系统与偏好设置", "系統與偏好設定", "System & Preferences"))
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
                Text(lang.t("辅助功能", "輔助使用", "Accessibility"))
                    .font(.system(size: 12.5, weight: .medium))

                Spacer()

                if controller.isAccessibilityGranted {
                    Button {
                        MacUnlocker.openAccessibilitySettings()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                            Text(lang.t("已授权", "已授權", "Granted"))
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .opacity(0.75)
                        }
                        .foregroundStyle(uiGreen)
                        .compositingGroup()
                    }
                    .buttonStyle(.plain)
                    .help(lang.t("打开辅助功能设置", "開啟輔助使用設定", "Open Accessibility Settings"))
                } else {
                    Button {
                        MacUnlocker.openAccessibilitySettings()
                    } label: {
                        Text(lang.t("去授权", "去授權", "Grant"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(uiOrangeButtonFill)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider().opacity(0.6)

            // 第二行：本机钥匙串开机密码（已保存时默认收起输入框，点击「更改」才展开）
            HStack(spacing: 6) {
                Text(lang.t("开机密码", "開機密碼", "Password"))
                    .font(.system(size: 12.5, weight: .medium))

                Spacer()

                if controller.hasPassword {
                    Button(isEditingPassword ? lang.t("取消", "取消", "Cancel") : lang.t("更新", "更新", "Update")) {
                        showDeletePasswordConfirm = false
                        passwordInput = ""
                        isEditingPassword.toggle()
                    }
                    .controlSize(.small)
                    .help(lang.t("重新录入解锁密码", "重新錄入解鎖密碼", "Re-enter password"))

                    Button(lang.t("删除", "刪除", "Delete")) {
                        isEditingPassword = false
                        passwordInput = ""
                        showDeletePasswordConfirm.toggle()
                    }
                    .controlSize(.small)
                    .help(lang.t("删除已保存的密码", "刪除已儲存的密碼", "Remove saved password"))

                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                        Text(lang.t("已保存", "已儲存", "Saved"))
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "key.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .opacity(0.75)
                    }
                    .foregroundStyle(uiGreen)
                    .compositingGroup()
                    .padding(.leading, 2)
                    .help(lang.t("已离线加密存于本机钥匙串", "已離線加密存於本機鑰匙圈", "Encrypted locally in Keychain"))
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11))
                        Text(lang.t("未设置", "未設定", "Not Set"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(uiOrange)
                    .compositingGroup()
                }
            }

            if !controller.hasPassword || isEditingPassword {
                HStack(spacing: 6) {
                    SecureField(
                        lang.t("输入当前 Mac 登录密码", "輸入目前 Mac 登入密碼", "Current Mac login password"),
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

                    Button(lang.t("保存", "儲存", "Save")) {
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
                    Text(lang.t("仅用于自动解锁（不会修改系统密码），离线加密存于本机钥匙串", "僅用於自動解鎖（不會修改系統密碼），離線加密存於本機鑰匙圈", "For auto-unlock only (never changes Mac password) · Local Keychain"))
                        .font(.system(size: 10))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.tertiary)
            }

            if showDeletePasswordConfirm && controller.hasPassword {
                VStack(alignment: .leading, spacing: 6) {
                    Text(lang.t("确认从本机钥匙串中删除开机密码？删除后将无法自动解锁 Mac。", "確認從本機鑰匙圈中刪除開機密碼？刪除後將無法自動解鎖 Mac。", "Remove login password from Keychain? Auto-unlock will stop working."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Spacer()
                        Button(lang.t("取消", "取消", "Cancel")) {
                            showDeletePasswordConfirm = false
                        }
                        .controlSize(.small)
                        destructivePillButton(lang.t("确认删除", "確認刪除", "Delete")) {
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
            Text(lang.t("防误锁与离开策略", "防誤鎖與離開策略", "Smart Lock & Leave Policy"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            toggleRow(
                title: lang.t("视频/会议防误锁", "影片/會議防誤鎖", "Skip Lock for Video/Calls"),
                isOn: $controller.preventLockOnDisplayAssertion
            )

            toggleRow(
                title: lang.t("播放音频时防误锁", "播放音訊時防誤鎖", "Skip Lock on Audio Output"),
                isOn: $controller.preventLockOnAudioPlayback
            )

            toggleRow(
                title: lang.t("离开时暂停媒体播放", "離開時暫停媒體播放", "Pause Media on Leave"),
                isOn: $controller.pauseMediaOnLeaveLock
            )

            HStack {
                Text(lang.t("离开时执行", "離開時執行", "On Leave"))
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
                title: lang.t("夜间免亮屏时段", "夜間免亮屏時段", "Quiet Hours (No Approach Wake)"),
                isOn: $controller.quietHoursEnabled
            )

            if controller.quietHoursEnabled {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(lang.t("时段", "時段", "Window"))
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

                        Text(lang.t("至", "至", "to"))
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
                    Text(lang.t(
                        "该时段内仅禁用靠近亮屏，碰键鼠仍可解锁",
                        "該時段內僅停用靠近亮屏，碰鍵鼠仍可解鎖",
                        "Disables approach wake only; keyboard/mouse still unlocks"
                    ))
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
                Text(lang.t("快捷指令联动", "捷徑自動化連動", "Shortcuts Automation"))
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
                .help(lang.t("刷新快捷指令列表", "重新整理捷徑列表", "Refresh Shortcuts"))
            }

            shortcutPickerRow(
                title: lang.t("离开锁屏时", "離開鎖屏時", "On Leave Lock"),
                selection: $controller.leaveShortcutName
            )

            shortcutPickerRow(
                title: lang.t("解锁回来时", "解鎖回來時", "On Unlock Return"),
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
                Text(lang.t("不触发", "不觸發", "None")).tag("")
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
                .help(lang.t("测试运行「\(current)」", "測試執行「\(current)」", "Test \"\(current)\""))
            }
        }
    }

    // MARK: - Sudo & System Card

    var systemCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                toggleRow(
                    title: lang.t("严格手动锁屏", "嚴格手動鎖屏", "Strict Manual Lock"),
                    isOn: $controller.strictManualLock
                )
                Text(lang.t(
                    "手动锁屏后本轮禁止自动解锁，需手输密码恢复",
                    "手動鎖屏後本輪禁止自動解鎖，需手輸密碼恢復",
                    "Block auto-unlock after manual lock until password is entered"
                ))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.6)

            toggleRow(title: lang.t("终端 sudo 免密", "終端機 sudo 免密", "Passwordless sudo"), isOn: $controller.sudoUnlockEnabled)

            if controller.sudoUnlockEnabled && !controller.isSudoPamInstalled {
                HStack(spacing: 6) {
                    Text(lang.t("需运行一次 PAM 安装脚本", "需執行一次 PAM 安裝腳本", "Run PAM install script once"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(lang.t("复制命令", "複製指令", "Copy")) {
                        let cmd = controller.installSudoPamCommand
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        controller.setStatusMessage(
                            "已复制 PAM 安装命令，粘贴到终端运行即可",
                            "已複製 PAM 安裝指令，貼上到終端機執行即可",
                            "PAM install command copied"
                        )
                    }
                    .controlSize(.mini)
                }
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 3) {
                toggleRow(
                    title: lang.t("局域网多机冲突检测", "區域網路多機衝突偵測", "LAN Multi-Mac Conflict Alert"),
                    isOn: $controller.lanConflictDetectionEnabled
                )
                Text(lang.t(
                    "通过 Bonjour 发现同局域网绑定同一设备的其他 Mac 并提醒",
                    "透過 Bonjour 發現同區域網路綁定同一裝置的其他 Mac 並提醒",
                    "Detect other Macs on LAN bound to the same device via Bonjour"
                ))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if controller.lanConflictDetectionEnabled {
                VStack(alignment: .leading, spacing: 3) {
                    toggleRow(
                        title: lang.t("同桌多机信号共享", "同桌多機訊號共享", "Same-Desk Signal Sharing"),
                        isOn: $controller.lanSignalRelayEnabled
                    )
                    Text(lang.t(
                        "仅适合同桌多台 Mac：双方均开启后自动共享实时信号（绝不传输密码）",
                        "僅適合同桌多台 Mac：雙方均開啟後自動共享即時訊號（絕不傳輸密碼）",
                        "For Macs on the same desk: share live RSSI when both opt in (no passwords sent)"
                    ))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.6)

            toggleRow(
                title: lang.t("开机自动启动", "開機自動啟動", "Launch at Login"),
                isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                )
            )

            HStack {
                Text(lang.t("外观", "外觀", "Appearance"))
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                HStack(spacing: 10) {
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
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Text(lang.t("语言", "語言", "Language"))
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
                Text(lang.t("关于", "關於", "About"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("MIT License")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                Text(lang.t("当前版本", "目前版本", "Version"))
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
                        Text(lang.t("检查更新", "檢查更新", "Check"))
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
                    title: lang.t("自动检查更新", "自動檢查更新", "Auto-Check Updates"),
                    isOn: Binding(
                        get: { updater.autoCheckEnabled },
                        set: { updater.autoCheckEnabled = $0 }
                    )
                )
                Text(lang.t(
                    "开启后每天最多静默检查一次；关闭后仅手动点击时联网",
                    "開啟後每天最多靜默檢查一次；關閉後僅手動點擊時聯網",
                    "Checks at most once per day; turn off for manual-only checks"
                ))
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
                    title: lang.t("更新日志", "更新日誌", "Changelog"),
                    urlString: "https://github.com/\(MacUpdateManager.githubRepo)/blob/main/CHANGELOG.md"
                )
                aboutLinkButton(
                    title: lang.t("反馈问题", "回報問題", "Issues"),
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
                    Text(lang.t("上次检查：", "上次檢查：", "Last checked: "))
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
                Text(lang.t("正在检查 GitHub 最新版本…", "正在檢查 GitHub 最新版本…", "Checking GitHub Releases…"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .upToDate(let latest):
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(uiGreen)
                Text(lang.t(
                    "当前已是最新版本（v\(latest)）",
                    "目前已是最新版本（v\(latest)）",
                    "You're up to date (v\(latest))"
                ))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(lang.t(
                        "发现新版本 v\(release.version)",
                        "發現新版本 v\(release.version)",
                        "New version v\(release.version)"
                    ))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(uiBlue)
                    Spacer()
                    Button(lang.t("查看详情", "查看詳情", "Notes")) {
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
                            Text(lang.t("立即更新并重启", "立即更新並重新啟動", "Update & Restart"))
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
                            Text(lang.t("前往 GitHub 下载", "前往 GitHub 下載", "Download on GitHub"))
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
                    Text(lang.t(
                        "正在下载 v\(release.version)（\(Int(progress * 100))%）…",
                        "正在下載 v\(release.version)（\(Int(progress * 100))%）…",
                        "Downloading v\(release.version) (\(Int(progress * 100))%)…"
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button(lang.t("取消", "取消", "Cancel")) {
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
                Text(lang.t("正在校验 v\(release.version) 安装包…", "正在校驗 v\(release.version) 安裝包…", "Verifying v\(release.version)…"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .signing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(lang.t("正在使用本机固定证书签名…", "正在使用本機固定憑證簽名…", "Re-signing with local cert…"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .installing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(lang.t("正在替换并重启 Owlock…", "正在替換並重新啟動 Owlock…", "Installing and restarting…"))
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
                    Button(lang.t("重试", "重試", "Retry")) {
                        Task {
                            await updater.checkForUpdates(silent: false, language: lang)
                        }
                    }
                    .controlSize(.mini)
                    Button(lang.t("打开 Releases 页面", "開啟 Releases 頁面", "Open Releases")) {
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
                tooltip: lang.t("返回主面板", "返回主面板", "Back")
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
                tooltip: lang.t("退出 Owlock", "結束 Owlock", "Quit Owlock")
            ) {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.top, 2)
    }
}
