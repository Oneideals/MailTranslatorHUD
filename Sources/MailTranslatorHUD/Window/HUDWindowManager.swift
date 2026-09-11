import AppKit
import SwiftUI

@MainActor
public final class HUDWindowManager {
    public static let shared = HUDWindowManager()

    private var panel: NSPanel?
    private var isVisible: Bool = false

    private init() {}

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

        panel.setFrame(targetFrame, display: true, animate: true)
        panel.orderFrontRegardless()
        panel.makeKey()
        isVisible = true
    }

    /// 隐藏 HUD
    public func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    /// 切换显示状态
    public func toggle() {
        if isVisible {
            hide()
        } else {
            show(snapToMail: AppSettings.shared.autoSnapToMailWindow)
        }
    }
}
