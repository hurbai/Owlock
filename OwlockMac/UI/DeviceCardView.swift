import SwiftUI

struct DeviceCardView: View {
    @ObservedObject var controller: MacAppController
    let showSignalChart: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var editingSingleDeviceId: UUID? = nil
    @State private var singleRenameInput = ""

    private var lang: AppLanguage { controller.appLanguage }

    private var inRange: Bool {
        guard let rssi = controller.currentRSSI else { return false }
        return Double(rssi) >= controller.rssiThreshold
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            singleDeviceContent

            if showSignalChart && controller.hasActivePairedDevice && !controller.rssiHistory.isEmpty {
                SignalHistoryChart(
                    samples: controller.rssiHistory,
                    unlockThreshold: controller.isEnabled ? controller.rssiThreshold : nil,
                    lockThreshold: controller.autoLockOnLeave ? controller.lockRssiThreshold : nil,
                    lineColor: controller.isPaused
                        ? .secondary
                        : (inRange ? OwlockTheme.uiGreen(colorScheme) : OwlockTheme.uiOrange(colorScheme)),
                    lang: lang
                )
            }
        }
        .cardStyle()
        .onReceive(NotificationCenter.default.publisher(for: .owlockPanelDidClose)) { _ in
            editingSingleDeviceId = nil
            singleRenameInput = ""
        }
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
                            deviceIconBadge(systemName: DeviceClassifier.iconName(for: dev), connected: keyConnected)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(dev.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                if let rssi = liveRssi {
                                    Text(lang.f("main.connected_dbm", lang.shortDistance(for: Double(rssi)), String(rssi)))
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
                            Text(lang.f("main.add_backup_key_up_to", String(MacAppController.maxSingleModeDevices)))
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
        let uiGreen = OwlockTheme.uiGreen(colorScheme)
        let uiBlue = OwlockTheme.uiBlue(colorScheme)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(isBackupPicker
                     ? lang.s("main.select_backup_key")
                     : lang.s("main.select_a_nearby_device"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)

                SegmentedPillControl(
                    selection: $controller.singleFilterPhonesAndWatchesOnly,
                    options: [
                        SegmentedPillOption(
                            value: true,
                            title: lang.s("main.phones_watches"),
                            help: lang.s("main.click_to_show_phones_watches")
                        ),
                        SegmentedPillOption(
                            value: false,
                            title: lang.s("main.show_all"),
                            help: lang.s("main.click_to_show_all_nearby")
                        )
                    ],
                    fontSize: 10,
                    horizontalPadding: 6,
                    verticalPadding: 2
                )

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
                                Image(systemName: DeviceClassifier.iconName(for: dev))
                                    .font(.system(size: 11))
                                    .foregroundStyle(isClosest ? uiGreen : uiBlue)
                                    .frame(width: 16)
                                Text(dev.name)
                                    .font(.system(size: 11.5, weight: isClosest ? .semibold : .regular))
                                    .lineLimit(1)
                                if isClosest {
                                    Text(lang.s("main.near"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(uiGreen.opacity(0.18))
                                        .foregroundStyle(uiGreen)
                                        .clipShape(Capsule())
                                }
                                Spacer()
                                Text("\(lang.shortDistance(for: Double(dev.rssi))) · \(dev.rssi)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(isClosest ? uiGreen : .secondary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .background(isClosest ? uiGreen.opacity(0.1) : Color.primary.opacity(0.04))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isClosest ? uiGreen.opacity(0.35) : Color.clear, lineWidth: 0.75)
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

    private func deviceIconBadge(systemName: String, connected: Bool) -> some View {
        let uiGreen = OwlockTheme.uiGreen(colorScheme)
        return ZStack {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill((connected ? uiGreen : Color.secondary).opacity(0.14))
                .frame(width: 28, height: 28)
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(connected ? uiGreen : .secondary)
        }
    }
}
