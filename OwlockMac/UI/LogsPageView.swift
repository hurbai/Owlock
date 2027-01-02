import SwiftUI
import AppKit

struct LogsPageView: View {
    @ObservedObject var controller: MacAppController
    let anchoredPageHeight: CGFloat
    let onBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var logKeyOnly = true
    @State private var recentLogs: [MacAppController.LogEntry] = []
    @State private var hasLoadedLogs = false

    private var lang: AppLanguage { controller.appLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                PanelNavRow(backTitle: lang.s("logs.back"), onBack: onBack) {
                    SegmentedPillControl(
                        selection: $logKeyOnly,
                        options: [
                            SegmentedPillOption(value: true, title: lang.s("logs.key")),
                            SegmentedPillOption(value: false, title: lang.s("logs.all"))
                        ],
                        onSelect: { _ in reloadLogs() }
                    )
                }

                statsStrip

                logsCard
                    .frame(maxHeight: .infinity)
            }
            .frame(height: anchoredPageHeight, alignment: .top)

            logsFooterSection
        }
        .onAppear {
            reloadLogs()
        }
        .onChange(of: controller.appLanguage) { _, _ in
            reloadLogs()
        }
    }

    private var statsStrip: some View {
        let stats = controller.unlockStats
        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(OwlockTheme.uiGreen(colorScheme))
                Text(lang.f(
                    "logs.unlocks_1st_sudo",
                    String(stats.totalUnlocks),
                    String(stats.firstRoundHitRate),
                    String(stats.sudoUnlocks)
                ))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 4)
            if stats.totalUnlocks > 0 || stats.sudoUnlocks > 0 || stats.autoLocks > 0 {
                Button {
                    controller.resetUnlockStats()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(lang.s("logs.reset_stats_stored_locally_only"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(lang.s("logs.all_stats_stored_locally_on"))
    }

    private var logsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if recentLogs.isEmpty {
                if hasLoadedLogs {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 20))
                            .foregroundStyle(.tertiary)
                        Text(lang.s("logs.no_recent_events"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                SlimScrollView(indicatorOffsetX: 6, trailingInset: 2) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(recentLogs.enumerated()), id: \.element.id) { idx, entry in
                            HStack(alignment: .top, spacing: 7) {
                                Circle()
                                    .fill(logColor(for: entry.kind))
                                    .frame(width: 6, height: 6)
                                    .padding(.top, 4.5)
                                Text(entry.message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                if !entry.time.isEmpty {
                                    Text(entry.time)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .fixedSize()
                                        .padding(.top, 1.5)
                                }
                            }
                            .padding(.vertical, 5.5)

                            if idx < recentLogs.count - 1 {
                                Divider().opacity(0.35)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .cardStyle()
    }

    private var logsFooterSection: some View {
        HStack(spacing: 6) {
            FooterIconButton(
                systemName: "chevron.left",
                tooltip: lang.s("logs.back_2"),
                action: onBack
            )

            FooterIconButton(
                systemName: "arrow.clockwise",
                tooltip: lang.s("logs.refresh")
            ) {
                reloadLogs()
            }

            FooterIconButton(
                systemName: "folder",
                tooltip: lang.s("logs.open_raw_log_file")
            ) {
                if NSEvent.modifierFlags.contains(.option) {
                    controller.openDebugLogFile()
                } else {
                    controller.openLogFile()
                }
            }

            if controller.debugTraceEnabled {
                FooterIconButton(
                    systemName: "ant",
                    tooltip: lang.s("logs.open_debug_log_file")
                ) {
                    controller.openDebugLogFile()
                }
            }

            FooterIconButton(
                systemName: "trash",
                tooltip: lang.s("logs.clear_logs")
            ) {
                controller.clearLogFile()
                recentLogs = []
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

    private func reloadLogs() {
        let keyOnly = logKeyOnly
        let limit = keyOnly ? 50 : 80
        Task {
            let loaded = await controller.loadRecentLogsAsync(keyOnly: keyOnly, limit: limit)
            guard logKeyOnly == keyOnly else { return }
            recentLogs = loaded
            hasLoadedLogs = true
        }
    }

    private func logColor(for kind: MacAppController.LogEntry.Kind) -> Color {
        switch kind {
        case .unlock: return OwlockTheme.uiGreen(colorScheme)
        case .lock: return OwlockTheme.uiOrange(colorScheme)
        case .sudo: return OwlockTheme.uiBlue(colorScheme)
        case .warn: return .red.opacity(0.85)
        case .info: return .secondary
        }
    }
}
