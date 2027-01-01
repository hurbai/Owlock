import SwiftUI
import AppKit
import Combine

@main
struct OwlockMacApp: App {
    @NSApplicationDelegateAdaptor(OwlockAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

private final class OwlockFloatingPanel: NSPanel {
    /// 锚定浮窗顶边与左边坐标：当 SwiftUI 内容高度变化触发窗口 resize 时，
    /// 同步保持顶边紧贴菜单栏下方不跳动（彻底消除 AppKit 默认以左下角为原点导致的顶部闪烁）
    var pinnedTopY: CGFloat?
    var pinnedOriginX: CGFloat?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.setFrame(anchoredFrame(frameRect), display: flag)
        CATransaction.commit()
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.setFrame(anchoredFrame(frameRect), display: displayFlag, animate: false)
        CATransaction.commit()
    }

    private func anchoredFrame(_ frameRect: NSRect) -> NSRect {
        var rect = frameRect
        if let topY = pinnedTopY {
            rect.origin.y = round(topY - rect.size.height)
        }
        if let originX = pinnedOriginX {
            rect.origin.x = round(originX)
        }
        return rect
    }
}

@MainActor
final class OwlockAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var controller: MacAppController!
    private var statusItem: NSStatusItem!
    private var panel: OwlockFloatingPanel!
    private var hostingController: NSHostingController<MenuBarView>!
    private var lastResignCloseUptime: TimeInterval = 0
    private var cancellables: Set<AnyCancellable> = []

    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningUnderXCTest else { return }
        // 单实例保护：若已有旧版/重复 Owlock 进程在运行，先结束旧进程并等待其退出，避免互相抢占蓝牙与 sudo 套接字
        if let bundleId = Bundle.main.bundleIdentifier {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != myPID && !$0.isTerminated }
            if !others.isEmpty {
                for app in others {
                    app.terminate()
                }
                let deadline = Date().addingTimeInterval(0.6)
                while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
                    usleep(25_000)
                }
                for app in others where !app.isTerminated {
                    app.forceTerminate()
                }
            }
        }
        // 将本 App 内的悬停提示延迟从系统默认 ~1.5 秒缩短至 0.25 秒
        UserDefaults.standard.set(250, forKey: "NSInitialToolTipDelay")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningUnderXCTest else { return }
        // 若用户通过 .dmg 手动拖入 /Applications 首次打开（当前为临时 Ad-hoc 签名），
        // 在初始化蓝牙、辅助功能与钥匙串之前先完成本机 20 年证书自签名并秒级重启，使首次授权永久绑定固定证书
        if AppBundleInstaller.isInstalledInApplicationsFolder() && LocalCodeSigner.isBundleAdHocSigned() {
            Task { @MainActor in
                let restarting = await AppBundleInstaller.bootstrapSelfSignatureOnFirstLaunchIfNeeded()
                if !restarting {
                    self.startMainInterface()
                }
            }
            return
        }
        startMainInterface()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if controller != nil, panel != nil, !panel.isVisible {
            openPanel()
        }
        return true
    }

    private func startMainInterface() {
        controller = MacAppController()

        // 无边框居中毛玻璃浮窗：严格居中于猫头鹰图标正下方、无顶部三角箭头、彻底杜绝 NSPopover 吞点击问题
        hostingController = NSHostingController(rootView: MenuBarView(controller: controller))
        hostingController.sizingOptions = [.preferredContentSize]

        let visualEffect = NSVisualEffectView()
        visualEffect.material = .popover
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.maskImage = Self.roundedCornerMask(radius: 16)
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 16
        visualEffect.layer?.masksToBounds = true

        let hostView = hostingController.view
        hostView.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hostView)
        NSLayoutConstraint.activate([
            hostView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            hostView.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hostView.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor)
        ])

        panel = OwlockFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: OwlockPanelMetrics.width, height: 520),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = visualEffect
        panel.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.action = #selector(togglePanel(_:))
            button.target = self
            button.sendAction(on: [.leftMouseDown])
            updateStatusIcon(connected: controller.isPhoneConnected, paused: controller.isPaused)
        }

        // 实时同步菜单栏猫头鹰醒/睡图标
        controller.$isPhoneConnected
            .combineLatest(controller.$isPaused)
            .receive(on: RunLoop.main)
            .sink { [weak self] connected, paused in
                self?.updateStatusIcon(connected: connected, paused: paused)
            }
            .store(in: &cancellables)

        // 同步外观切换至浮窗玻璃底板
        controller.$appAppearance
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.appearance = NSApp.appearance
            }
            .store(in: &cancellables)

        // 内容高度动态变化（展开密码区/折叠折线图/切模式等）时同步保持顶部紧贴菜单栏下方居中
        NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: hostView)
            .sink { [weak self] _ in
                guard let self, self.panel.isVisible else { return }
                self.repositionPanelUnderStatusIcon()
            }
            .store(in: &cancellables)
        hostView.postsFrameChangedNotifications = true

        // 首次自签名转正自动重启后，主动弹出菜单栏主面板引导用户完成首次权限与设备绑定
        if UserDefaults.standard.bool(forKey: OwlockDefaults.Key.openPanelAfterBootstrap) {
            UserDefaults.standard.removeObject(forKey: OwlockDefaults.Key.openPanelAfterBootstrap)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, !self.panel.isVisible else { return }
                self.openPanel()
            }
        }
    }

    private func updateStatusIcon(connected: Bool, paused: Bool) {
        let name = (connected && !paused) ? "MenuBarOwlAwake" : "MenuBarOwlSleep"
        let img = NSImage(named: name)
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc private func togglePanel(_ sender: AnyObject?) {
        if panel.isVisible {
            closePanel()
            return
        }
        // 若刚因点击菜单栏图标触发了失焦收起（< 0.12s），避免同一点击又立刻弹开
        if ProcessInfo.processInfo.systemUptime - lastResignCloseUptime < 0.12 {
            return
        }
        openPanel()
    }

    private func openPanel() {
        controller.refreshSystemStatus()
        controller.setPopoverVisible(true)
        panel.appearance = NSApp.appearance
        repositionPanelUnderStatusIcon()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func closePanel() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        controller.setPopoverVisible(false)
        NotificationCenter.default.post(name: .owlockPanelDidClose, object: nil)
    }

    private func repositionPanelUnderStatusIcon() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let buttonRectOnScreen = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let fittingSize = hostingController.view.fittingSize
        let panelWidth = max(OwlockPanelMetrics.width, fittingSize.width)
        let panelHeight = max(200, fittingSize.height)

        var x = buttonRectOnScreen.midX - panelWidth / 2.0
        let topY = round(buttonRectOnScreen.minY - 6.0)
        let y = topY - panelHeight

        if let screen = buttonWindow.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let minX = visible.minX + 8.0
            let maxX = visible.maxX - panelWidth - 8.0
            x = min(max(x, minX), maxX)
        }

        let targetFrame = NSRect(x: round(x), y: round(y), width: round(panelWidth), height: round(panelHeight))
        panel.pinnedTopY = topY
        panel.pinnedOriginX = round(x)

        guard abs(panel.frame.origin.x - targetFrame.origin.x) >= 0.5
                || abs(panel.frame.origin.y - targetFrame.origin.y) >= 0.5
                || abs(panel.frame.size.width - targetFrame.size.width) >= 0.5
                || abs(panel.frame.size.height - targetFrame.size.height) >= 0.5 else {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(targetFrame, display: false, animate: false)
        CATransaction.commit()
        panel.invalidateShadow()
    }

    private static func roundedCornerMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    func windowDidResignKey(_ notification: Notification) {
        guard panel.isVisible else { return }
        lastResignCloseUptime = ProcessInfo.processInfo.systemUptime
        closePanel()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }
}
