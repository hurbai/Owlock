import SwiftUI

extension MenuBarView {

    // MARK: - Logs Page

    var logsNavRow: some View {
        HStack(spacing: 6) {
            Button {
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

            HStack(spacing: 2) {
                logFilterPill(title: lang.t("关键记录", "關鍵記錄", "Key"), selected: logKeyOnly) {
                    logKeyOnly = true
                    reloadLogs()
                }
                logFilterPill(title: lang.t("最近全部", "最近全部", "All"), selected: !logKeyOnly) {
                    logKeyOnly = false
                    reloadLogs()
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        }
        .padding(.horizontal, 3)
        .padding(.top, 1)
    }

    private func logFilterPill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    Group {
                        if selected {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color(nsColor: .controlBackgroundColor))
                        }
                    }
                )
        }
        .buttonStyle(.plain)
    }

    var statsStrip: some View {
        let stats = controller.unlockStats
        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(uiGreen)
                Text(lang.t(
                    "已解锁 \(stats.totalUnlocks) 次 · 首轮命中 \(stats.firstRoundHitRate)% · sudo \(stats.sudoUnlocks) 次",
                    "已解鎖 \(stats.totalUnlocks) 次 · 首輪命中 \(stats.firstRoundHitRate)% · sudo \(stats.sudoUnlocks) 次",
                    "\(stats.totalUnlocks) unlocks · \(stats.firstRoundHitRate)% 1st · \(stats.sudoUnlocks) sudo"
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
                .help(lang.t("清零统计（全部数据仅存于本机）", "歸零統計（全部資料僅存於本機）", "Reset stats (stored locally only)"))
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
        .help(lang.t("全部数据仅存于本机", "全部資料僅存於本機", "All stats stored locally on this Mac"))
    }

    var logsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if recentLogs.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text(lang.t("暂无运行记录", "暫無執行記錄", "No recent events"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    var logsFooterSection: some View {
        HStack(spacing: 6) {
            FooterIconButton(
                systemName: "chevron.left",
                tooltip: lang.t("返回主面板", "返回主面板", "Back")
            ) {
                currentPage = .main
            }

            FooterIconButton(
                systemName: "arrow.clockwise",
                tooltip: lang.t("刷新日志", "重新整理日誌", "Refresh")
            ) {
                reloadLogs()
            }

            FooterIconButton(
                systemName: "folder",
                tooltip: lang.t("打开原日志文件", "打開原日誌檔案", "Open Raw Log File")
            ) {
                controller.openLogFile()
            }

            FooterIconButton(
                systemName: "trash",
                tooltip: lang.t("清空日志", "清空日誌", "Clear Logs")
            ) {
                controller.clearLogFile()
                recentLogs = []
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

    func reloadLogs() {
        recentLogs = controller.loadRecentLogs(keyOnly: logKeyOnly, limit: logKeyOnly ? 50 : 80)
    }

    private func logColor(for kind: MacAppController.LogEntry.Kind) -> Color {
        switch kind {
        case .unlock: return uiGreen
        case .lock: return uiOrange
        case .sudo: return uiBlue
        case .warn: return .red.opacity(0.85)
        case .info: return .secondary
        }
    }
}
