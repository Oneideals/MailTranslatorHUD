import AppKit
import SwiftUI

@MainActor
public final class HUDWindowManager {
    public static let shared = HUDWindowManager()

    private var panel: NSPanel?
    private var isVisible: Bool = false

    public var isHUDVisible: Bool { isVisible }

    private init() {}

    private var isProgrammaticClosing: Bool = false

    public func setupWindow() {
        if panel != nil { return }

        let styleMask: NSWindow.StyleMask = [
            .titled,
            .closable,
            .resizable,
            .fullSizeContentView,
            .nonactivatingPanel
        ]

        let newPanel = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 440, height: 680),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )

        newPanel.isFloatingPanel = true
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.titleVisibility = .hidden
        newPanel.titlebarAppearsTransparent = true
        newPanel.isMovableByWindowBackground = true
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: newPanel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isVisible = false
                // 如果不是内部联动代码触发的关闭，说明是用户手动点击红叉或快捷键关闭浮窗
                if !self.isProgrammaticClosing {
                    MailWatcherService.shared.notifyUserDismissedHUD()
                }
            }
        }

        let contentView = HUDContentView()
        newPanel.contentView = NSHostingView(rootView: contentView)

        self.panel = newPanel
    }

    /// 显示并贴边吸附至 Mail 窗口
    public func show(snapToMail: Bool = true) {
        setupWindow()
        guard let panel = self.panel else { return }

        var targetFrame: NSRect
        if snapToMail {
            let mailFrame = MailScriptService.shared.getMailWindowFrame()
            targetFrame = WindowPlacementService.shared.calculateHUDFrame(mailFrame: mailFrame)
        } else {
            targetFrame = panel.frame
        }

        // 使用 animate: false 实现零延迟干脆利落的同步对齐弹出，杜绝迟滞拉伸感
        panel.setFrame(targetFrame, display: true, animate: false)
        panel.orderFrontRegardless()
        panel.makeKey()
        isVisible = true

        // 浮窗被主动呈现，重置手动隐藏状态
        MailWatcherService.shared.notifyHUDShown()
    }

    /// 当 Mail 窗口移动或尺寸变化时，实时同步浮窗位置与高度（不闪烁、不重新弹起）
    public func updateFrameIfNeeded(mailFrame: CGRect) {
        guard isVisible, let panel = self.panel else { return }
        let targetFrame = WindowPlacementService.shared.calculateHUDFrame(mailFrame: mailFrame)
        if abs(panel.frame.origin.x - targetFrame.origin.x) > 2 ||
           abs(panel.frame.origin.y - targetFrame.origin.y) > 2 ||
           abs(panel.frame.height - targetFrame.height) > 2 {
            panel.setFrame(targetFrame, display: true, animate: false)
        }
    }

    /// 隐藏 HUD
    public func hide(isUserInitiated: Bool = false) {
        if isUserInitiated {
            MailWatcherService.shared.notifyUserDismissedHUD()
        }

        isProgrammaticClosing = true
        panel?.orderOut(nil)
        isVisible = false
        isProgrammaticClosing = false
    }

    /// 切换显示状态
    public func toggle() {
        if isVisible {
            hide(isUserInitiated: true)
        } else {
            show(snapToMail: AppSettings.shared.autoSnapToMailWindow)
        }
    }
}
