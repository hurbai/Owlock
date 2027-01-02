import SwiftUI

struct LanConflictBannerView: View {
    @ObservedObject var controller: MacAppController
    let conflict: MacLanCoordinator.ConflictNotice
    var onOpenSettings: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var lang: AppLanguage { controller.appLanguage }

    @MainActor
    static func visibleConflict(for controller: MacAppController) -> MacLanCoordinator.ConflictNotice? {
        guard controller.lanConflictDetectionEnabled else { return nil }
        // 若双方已配对且均开启同局域网共享，始终以柔和蓝条展示共享状态；否则按用户是否点过忽略过滤提醒
        if let paired = controller.lanConflicts.first(where: { $0.isActivelyRelaying || (controller.lanSignalRelayEnabled && $0.peerRelayEnabled && $0.isPaired) }) {
            return paired
        }
        return controller.lanConflicts.first { notice in
            controller.dismissedLanConflictSignature != notice.signature
        }
    }

    var body: some View {
        let separator = (lang.resolved == .en) ? ", " : "、"
        let deviceLabel = conflict.deviceNames.joined(separator: separator)
        let bothRelayEnabled = controller.lanSignalRelayEnabled && conflict.peerRelayEnabled
        let isRelayActive = (bothRelayEnabled && conflict.isPaired) || conflict.isActivelyRelaying || controller.activeLanRelayPeerName == conflict.peerHostName
        let needsPairing = controller.lanSignalRelayEnabled && !conflict.isPaired
        let isSignalCurrentlyLive = controller.isPhoneConnected
            || conflict.peerHoldingActiveBLE
            || conflict.isActivelyRelaying
            || controller.activeLanRelayPeerName == conflict.peerHostName
        let waitingPeerRelay = controller.lanSignalRelayEnabled && conflict.isPaired && !conflict.peerRelayEnabled
        let uiBlue = OwlockTheme.uiBlue(colorScheme)
        let tint: Color = isRelayActive ? uiBlue : OwlockTheme.uiOrange(colorScheme)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isRelayActive ? "lock.shield.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(tint)
                .font(.system(size: 13.5))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if isRelayActive {
                    Text(lang.s(isSignalCurrentlyLive ? "main.lan_desk_collaboration_active" : "main.lan_desk_collaboration_standby"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(lang.f("main.sharing_signal_with", conflict.peerHostName, deviceLabel))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if needsPairing {
                    Text(lang.s("main.lan_pairing_required_title"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(lang.f("main.lan_pairing_required_desc", conflict.peerHostName, deviceLabel))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let onOpenSettings {
                        HStack(spacing: 6) {
                            Button {
                                onOpenSettings()
                            } label: {
                                Text(lang.s("main.go_to_pair"))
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
                } else {
                    if conflict.peerHoldingActiveBLE {
                        Text(lang.s("main.another_mac_is_connected"))
                            .font(.system(size: 11.5, weight: .semibold))
                    } else {
                        Text(lang.s("main.shared_device_detected_on_lan"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }

                    Text(waitingPeerRelay
                         ? lang.f("main.also_enable_same_desk_signal", conflict.peerHostName, deviceLabel)
                         : (conflict.peerHoldingActiveBLE
                            ? lang.f("main.on_lan_is_connected_to", conflict.peerHostName, deviceLabel)
                            : lang.f("main.on_lan_also_bound", conflict.peerHostName, deviceLabel)))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !controller.lanSignalRelayEnabled {
                        HStack(spacing: 6) {
                            Button {
                                controller.enableLanSignalRelayFromBanner()
                                if !conflict.isPaired {
                                    onOpenSettings?()
                                }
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
}
