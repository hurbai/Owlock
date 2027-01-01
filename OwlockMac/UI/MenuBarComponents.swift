import SwiftUI

// MARK: - Panel Metrics & Theme

enum OwlockPanelMetrics {
    static let width: CGFloat = 316
    static let defaultAnchoredHeight: CGFloat = 480
    static let minAnchoredHeight: CGFloat = 360
    static let maxAnchoredHeight: CGFloat = 760
}

enum OwlockTheme {
    static func uiGreen(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.28, green: 0.84, blue: 0.48) : .green
    }

    static func uiOrange(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.95, green: 0.56, blue: 0.16) : .orange
    }

    static func uiOrangeButtonFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.82, green: 0.43, blue: 0.08) : .orange
    }

    static func uiRedButtonFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.78, green: 0.17, blue: 0.19) : .red
    }

    static func uiBlue(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.36, green: 0.65, blue: 1.0) : .blue
    }
}

// MARK: - Shared UI Controls

struct SegmentedPillOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    let help: String?

    var id: Value { value }

    init(value: Value, title: String, help: String? = nil) {
        self.value = value
        self.title = title
        self.help = help
    }
}

struct SegmentedPillControl<Value: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selection: Value
    let options: [SegmentedPillOption<Value>]
    var fontSize: CGFloat = 10.5
    var horizontalPadding: CGFloat = 7
    var verticalPadding: CGFloat = 2.5
    var onSelect: ((Value) -> Void)? = nil

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                segmentButton(option: option, isSelected: selection == option.value)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
    }

    @ViewBuilder
    private func segmentButton(option: SegmentedPillOption<Value>, isSelected: Bool) -> some View {
        let button = Button {
            selection = option.value
            onSelect?(option.value)
        } label: {
            Text(option.title)
                .font(.system(size: fontSize, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .background(
                    Group {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color(nsColor: .controlBackgroundColor))
                        }
                    }
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if let helpText = option.help {
            button.help(helpText)
        } else {
            button
        }
    }
}

struct RssiSliderSection: View {
    struct InlineWarning {
        let text: String
        let actionTitle: String
        let action: () -> Void
    }

    @Environment(\.colorScheme) private var colorScheme
    let title: String
    @Binding var value: Double
    let fartherLabel: String
    let closerLabel: String
    let lang: AppLanguage
    var warning: InlineWarning? = nil

    var body: some View {
        let uiOrange = OwlockTheme.uiOrange(colorScheme)
        let hasWarning = (warning != nil)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(lang.distanceText(for: value)) (\(Int(value.rounded())) dBm)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { value },
                    set: { value = $0.rounded() }
                ),
                in: OwlockDefaults.minRssiThreshold ... OwlockDefaults.maxRssiThreshold
            )
            .controlSize(.small)

            // 固定 18pt 单行底栏：普通刻度提示与窄间距提醒原地切换，不改变浮窗高度，彻底消除拖拽滑块时的闪烁
            ZStack {
                HStack {
                    Text(fartherLabel)
                    Spacer()
                    Text(closerLabel)
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .opacity(hasWarning ? 0 : 1)
                .allowsHitTesting(!hasWarning)

                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(uiOrange)
                    Text(warning?.text ?? "")
                        .font(.system(size: 10))
                        .foregroundStyle(uiOrange)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    Button {
                        warning?.action()
                    } label: {
                        Text(warning?.actionTitle ?? "")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(uiOrange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(uiOrange.opacity(colorScheme == .dark ? 0.20 : 0.14))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                .opacity(hasWarning ? 1 : 0)
                .allowsHitTesting(hasWarning)
            }
            .frame(height: 18)
        }
    }
}

struct CalibrationStepBox<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
        }
        .padding(8)
        .background(OwlockTheme.uiBlue(colorScheme).opacity(colorScheme == .dark ? 0.12 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct PanelNavRow<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let backTitle: String
    let onBack: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(backTitle)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(OwlockTheme.uiBlue(colorScheme))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer()

            trailing()
        }
        .padding(.horizontal, 3)
        .padding(.top, 1)
    }
}

struct ToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

struct ActionBannerView: View {
    @Environment(\.colorScheme) private var colorScheme
    let iconName: String
    let title: String
    let subtitle: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        let tint = OwlockTheme.uiOrange(colorScheme)
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(tint)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: action) {
                Text(actionTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(OwlockTheme.uiOrangeButtonFill(colorScheme))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(tint.opacity(colorScheme == .dark ? 0.18 : 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .compositingGroup()
    }
}

// MARK: - Signal History Chart

struct SignalHistoryChart: View {
    @Environment(\.colorScheme) private var colorScheme
    let samples: [RSSISample]
    let unlockThreshold: Double?
    let lockThreshold: Double?
    let lineColor: Color
    let lang: AppLanguage

    private let minRSSI: Double = -95
    private let maxRSSI: Double = -35

    var body: some View {
        let green = OwlockTheme.uiGreen(colorScheme)
        let orange = OwlockTheme.uiOrange(colorScheme)

        VStack(spacing: 4) {
            Canvas { context, size in
                let w = size.width
                let h = size.height
                guard w > 4, h > 4 else { return }

                func yPos(for rssi: Double) -> CGFloat {
                    let clamped = min(maxRSSI, max(minRSSI, rssi))
                    let ratio = (clamped - minRSSI) / (maxRSSI - minRSSI)
                    return h - CGFloat(ratio) * (h - 6) - 3
                }

                // 1. 解锁阈值虚线（绿）
                if let unlock = unlockThreshold {
                    let y = yPos(for: unlock)
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: w, y: y))
                    context.stroke(
                        path,
                        with: .color(green.opacity(0.55)),
                        style: StrokeStyle(lineWidth: 1, dash: [2.5, 2.5])
                    )
                }

                // 2. 锁屏阈值虚线（橙）
                if let lock = lockThreshold {
                    let y = yPos(for: lock)
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: w, y: y))
                    context.stroke(
                        path,
                        with: .color(orange.opacity(0.6)),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 2.5])
                    )
                }

                // 3. 最近 60 秒实时信号曲线（相邻两点间隔 > 8 秒时自动分段留白，不画假直线）
                guard !samples.isEmpty else { return }
                let now = max(Date(), samples.last?.timestamp ?? Date())
                let window: TimeInterval = 60.0

                var segments: [[CGPoint]] = []
                var currentSegment: [CGPoint] = []
                var prevTimestamp: Date? = nil

                for sample in samples {
                    let age = now.timeIntervalSince(sample.timestamp)
                    let xRatio = max(0, min(1, 1.0 - age / window))
                    let pt = CGPoint(x: CGFloat(xRatio) * (w - 6) + 3, y: yPos(for: Double(sample.rssi)))
                    if let prev = prevTimestamp, sample.timestamp.timeIntervalSince(prev) > 8.0 {
                        if !currentSegment.isEmpty {
                            segments.append(currentSegment)
                            currentSegment = []
                        }
                    }
                    currentSegment.append(pt)
                    prevTimestamp = sample.timestamp
                }
                if !currentSegment.isEmpty {
                    segments.append(currentSegment)
                }

                for points in segments {
                    if points.count >= 2 {
                        var linePath = Path()
                        linePath.move(to: points[0])
                        for idx in 1..<points.count {
                            let prev = points[idx - 1]
                            let curr = points[idx]
                            let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
                            linePath.addQuadCurve(to: mid, control: prev)
                        }
                        if let last = points.last {
                            linePath.addLine(to: last)
                        }

                        var areaPath = linePath
                        if let last = points.last, let first = points.first {
                            areaPath.addLine(to: CGPoint(x: last.x, y: h))
                            areaPath.addLine(to: CGPoint(x: first.x, y: h))
                            areaPath.closeSubpath()
                            context.fill(
                                areaPath,
                                with: .linearGradient(
                                    Gradient(colors: [lineColor.opacity(0.22), lineColor.opacity(0.01)]),
                                    startPoint: CGPoint(x: 0, y: 0),
                                    endPoint: CGPoint(x: 0, y: h)
                                )
                            )
                        }

                        context.stroke(
                            linePath,
                            with: .color(lineColor),
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                        )
                    } else if let single = points.first {
                        let dotRect = CGRect(x: single.x - 1.8, y: single.y - 1.8, width: 3.6, height: 3.6)
                        context.fill(Path(ellipseIn: dotRect), with: .color(lineColor.opacity(0.7)))
                    }
                }

                if let last = segments.last?.last {
                    let dotRect = CGRect(x: last.x - 2.6, y: last.y - 2.6, width: 5.2, height: 5.2)
                    context.fill(Path(ellipseIn: dotRect), with: .color(lineColor))
                }
            }
            .frame(height: 44)
            .background(Color.primary.opacity(0.035))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            HStack(spacing: 8) {
                Text(lang.s("ui.last_60s_signal"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                if unlockThreshold != nil {
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(green.opacity(0.75))
                            .frame(width: 8, height: 1.5)
                        Text(lang.s("ui.unlock"))
                    }
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                }
                if lockThreshold != nil {
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(orange.opacity(0.8))
                            .frame(width: 8, height: 1.5)
                        Text(lang.s("ui.lock"))
                    }
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Slim Scroll View

struct SlimScrollView<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var indicatorOffsetX: CGFloat = 6
    var trailingInset: CGFloat = 2
    var scrollToTargetID: String? = nil
    var scrollPulse: Int = 0
    @ViewBuilder let content: () -> Content

    @State private var scrollOffset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var followTargetUntil: Date = .distantPast

    var body: some View {
        if #available(macOS 15.0, *) {
            let isScrollable = contentHeight > viewportHeight + 2 && viewportHeight > 0
            ZStack(alignment: .topTrailing) {
                ScrollViewReader { proxy in
                    ScrollView {
                        content()
                            .padding(.trailing, isScrollable ? trailingInset : 0)
                            .background(HideNativeScroller())
                    }
                    .scrollIndicators(.never)
                    .onScrollGeometryChange(for: ScrollViewMetrics.self) { geo in
                        ScrollViewMetrics(
                            offsetY: geo.contentOffset.y,
                            contentHeight: geo.contentSize.height,
                            viewportHeight: geo.containerSize.height
                        )
                    } action: { _, newMetrics in
                        let heightChanged = abs(newMetrics.contentHeight - contentHeight) > 1
                        scrollOffset = newMetrics.offsetY
                        contentHeight = newMetrics.contentHeight
                        viewportHeight = newMetrics.viewportHeight
                        if heightChanged, Date() <= followTargetUntil, let target = scrollToTargetID {
                            proxy.scrollTo(target, anchor: .bottom)
                        }
                    }
                    .onAppear {
                        triggerScroll(proxy: proxy, animated: false)
                    }
                    .onChange(of: scrollToTargetID) { _, _ in
                        triggerScroll(proxy: proxy, animated: false)
                    }
                    .onChange(of: scrollPulse) { _, _ in
                        triggerScroll(proxy: proxy, animated: true)
                    }
                }

                if isScrollable {
                    let trackHeight = max(viewportHeight - 8, 20)
                    let thumbHeight = max(24, trackHeight * (viewportHeight / contentHeight))
                    let maxScroll = max(1, contentHeight - viewportHeight)
                    let progress = min(1, max(0, scrollOffset / maxScroll))
                    let thumbOffset = 4 + (trackHeight - thumbHeight) * progress

                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.28 : 0.22))
                        .frame(width: 3, height: thumbHeight)
                        .offset(x: indicatorOffsetX, y: thumbOffset)
                        .allowsHitTesting(false)
                }
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    content()
                }
                .scrollIndicators(.automatic)
                .onAppear {
                    triggerScroll(proxy: proxy, animated: false)
                }
                .onChange(of: scrollToTargetID) { _, _ in
                    triggerScroll(proxy: proxy, animated: false)
                }
                .onChange(of: scrollPulse) { _, _ in
                    triggerScroll(proxy: proxy, animated: true)
                }
            }
        }
    }

    private func triggerScroll(proxy: ScrollViewProxy, animated: Bool) {
        guard let target = scrollToTargetID else { return }
        followTargetUntil = Date().addingTimeInterval(0.45)
        let perform = {
            if animated {
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo(target, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(target, anchor: .bottom)
            }
        }
        if !animated {
            perform()
        }
        DispatchQueue.main.async {
            perform()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            if Date() <= followTargetUntil {
                perform()
            }
        }
    }
}

struct ScrollViewMetrics: Equatable {
    let offsetY: CGFloat
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
}

/// 彻底隐藏外接鼠标时 macOS 自动切换的粗白底旧式 NSScrollView 滚动条，由上方 3pt 细胶囊进度条替代
struct HideNativeScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> ScrollerHiderView {
        ScrollerHiderView()
    }

    func updateNSView(_ nsView: ScrollerHiderView, context: Context) {
        nsView.hideEnclosingScroller()
    }

    final class ScrollerHiderView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hideEnclosingScroller()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            hideEnclosingScroller()
        }

        override func layout() {
            super.layout()
            hideEnclosingScroller()
        }

        func hideEnclosingScroller() {
            var current: NSView? = self
            while let view = current {
                if let scrollView = view as? NSScrollView {
                    if scrollView.hasVerticalScroller {
                        scrollView.hasVerticalScroller = false
                    }
                    if scrollView.hasHorizontalScroller {
                        scrollView.hasHorizontalScroller = false
                    }
                    scrollView.scrollerStyle = .overlay
                    scrollView.autohidesScrollers = true
                    break
                }
                current = view.superview
            }
        }
    }
}

// MARK: - Footer & Card Styling

struct FooterIconButton: View {
    let systemName: String
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 28, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isHovered ? 0.12 : 0.06))
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

extension View {
    func cardStyle() -> some View {
        self
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
