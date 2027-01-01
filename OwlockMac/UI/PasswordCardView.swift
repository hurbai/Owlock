import SwiftUI

struct PasswordCardView: View {
    @ObservedObject var controller: MacAppController
    @Environment(\.colorScheme) private var colorScheme
    @State private var isEditingPassword = false
    @State private var showDeletePasswordConfirm = false
    @State private var passwordInput = ""

    private var lang: AppLanguage { controller.appLanguage }

    var body: some View {
        let uiGreen = OwlockTheme.uiGreen(colorScheme)
        let uiOrange = OwlockTheme.uiOrange(colorScheme)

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
                            .background(OwlockTheme.uiOrangeButtonFill(colorScheme))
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
                    .onSubmit { savePassword() }

                    Button(lang.s("settings.save")) {
                        savePassword()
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
                        Button {
                            showDeletePasswordConfirm = false
                            controller.deletePassword()
                            passwordInput = ""
                        } label: {
                            Text(lang.s("settings.delete_2"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(OwlockTheme.uiRedButtonFill(colorScheme))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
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
        .onReceive(NotificationCenter.default.publisher(for: .owlockPanelDidClose)) { _ in
            isEditingPassword = false
            showDeletePasswordConfirm = false
            passwordInput = ""
        }
    }

    private func savePassword() {
        guard !passwordInput.isEmpty else { return }
        controller.savePassword(passwordInput)
        passwordInput = ""
        isEditingPassword = false
        showDeletePasswordConfirm = false
    }
}
