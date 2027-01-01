import SwiftUI

struct ProximityCardView: View {
    @ObservedObject var controller: MacAppController
    @Environment(\.colorScheme) private var colorScheme

    private var lang: AppLanguage { controller.appLanguage }

    var body: some View {
        let uiBlue = OwlockTheme.uiBlue(colorScheme)
        let uiOrange = OwlockTheme.uiOrange(colorScheme)

        VStack(alignment: .leading, spacing: 9) {
            ToggleRow(title: lang.s("main.auto_unlock_mac"), isOn: $controller.isEnabled)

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

                RssiSliderSection(
                    title: lang.s("main.unlock_threshold"),
                    value: $controller.rssiThreshold,
                    fartherLabel: lang.s("main.farther"),
                    closerLabel: lang.s("main.closer"),
                    lang: lang
                )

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

            ToggleRow(title: lang.s("main.auto_lock_on_leave"), isOn: $controller.autoLockOnLeave)

            if controller.autoLockOnLeave {
                RssiSliderSection(
                    title: lang.s("main.lock_threshold"),
                    value: $controller.lockRssiThreshold,
                    fartherLabel: lang.s("main.farther_2"),
                    closerLabel: lang.s("main.closer_2"),
                    lang: lang
                )

                if controller.isEnabled {
                    let gap = Int((controller.rssiThreshold - controller.lockRssiThreshold).rounded())
                    if gap < OwlockDefaults.narrowThresholdGapWarning {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(uiOrange)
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
                        .background(uiOrange.opacity(colorScheme == .dark ? 0.12 : 0.08))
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
                CalibrationBannerView(controller: controller)
            }
        }
        .cardStyle()
    }
}

struct CalibrationBannerView: View {
    @ObservedObject var controller: MacAppController
    @Environment(\.colorScheme) private var colorScheme

    private var lang: AppLanguage { controller.appLanguage }

    var body: some View {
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
            CalibrationStepBox {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(lang.f("main.step_1_2_keep_device", String(secondsLeft)))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }

        case .waitingForFar:
            CalibrationStepBox {
                Text(lang.f("main.step_2_2_desk_saved", String(controller.calibrationNearAverage ?? -52)))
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

        case .walkingToFar(let secondsLeft):
            CalibrationStepBox {
                HStack(spacing: 6) {
                    Image(systemName: "figure.walk")
                        .foregroundStyle(OwlockTheme.uiBlue(colorScheme))
                        .font(.system(size: 12))
                    Text(lang.f("main.walk_to_your_lock_spot", String(secondsLeft)))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }

        case .samplingFar(let secondsLeft):
            CalibrationStepBox {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(lang.f("main.hold_still_sampling_away_spot", String(secondsLeft)))
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button(lang.s("settings.cancel")) { controller.cancelCalibration() }
                        .controlSize(.mini)
                }
            }
        }
    }
}
