import AppKit
import SwiftUI

@MainActor
public final class HUDWindowManager {
    public static let shared = HUDWindowManager(settings: .shared)
    private var panel: NSPanel?
    private let settings: AppSettings
    private let providedContent: AnyView?
    private let onUserDismiss: @MainActor () -> Void
    private var closeObserver: NSObjectProtocol?
    public private(set) var isHUDVisible = false
    public private(set) var isSettingsPresented = false

    init(settings: AppSettings, contentView: AnyView? = nil, onUserDismiss: (@MainActor () -> Void)? = nil) {
        self.settings = settings
        self.providedContent = contentView
        self.onUserDismiss = onUserDismiss ?? {
            if contentView == nil { MailWatcherService.shared.notifyUserDismissedHUD() }
        }
    }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    var windowForTesting: NSPanel? { panel }
    public var isCompanionFocused: Bool {
        guard isHUDVisible, let panel else { return false }
        return panel.isKeyWindow || panel.attachedSheet?.isKeyWindow == true
            || (NSApp.isActive && NSApp.keyWindow === panel)
    }

    public func setupWindow() {
        guard panel == nil else { return }
        let newPanel = NSPanel(contentRect: NSRect(x: 100, y: 100, width: 440, height: 680),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        newPanel.isReleasedWhenClosed = false
        newPanel.hidesOnDeactivate = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.titleVisibility = .hidden
        newPanel.titlebarAppearsTransparent = true
        newPanel.isMovableByWindowBackground = true
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
            object: newPanel, queue: .main) { [weak self] _ in
                // Native red close button and custom close button must preserve the same user intent.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isHUDVisible = false
                    self.onUserDismiss()
                    NotificationCenter.default.post(name: .hudVisibilityDidChange, object: false)
                }
            }
        newPanel.contentView = NSHostingView(rootView: providedContent ?? AnyView(HUDContentView()))
        panel = newPanel
        applyWindowPreferences()
    }

    public func applyWindowPreferences() {
        panel?.isFloatingPanel = settings.keepWindowOnTop
        panel?.level = settings.keepWindowOnTop ? .floating : .normal
    }

    public func setSettingsPresented(_ presented: Bool) {
        guard isSettingsPresented != presented else { return }
        isSettingsPresented = presented
        if providedContent == nil { MailWatcherService.shared.evaluateState() }
    }

    /// Automatic shows do not steal keyboard focus; explicit shows synchronize the selected mail once.
    public func show(snapToMail: Bool = true, mailFrame: CGRect? = nil, isUserInitiated: Bool = true) {
        setupWindow()
        guard let panel else { return }
        applyWindowPreferences()
        if !isSettingsPresented && snapToMail {
            // Automatic caller passes its off-main reading-window result, avoiding a second Apple Event.
            let frame = mailFrame ?? (providedContent == nil ? MailWatcherService.shared.lastKnownReadingWindowFrame : nil)
            panel.setFrame(WindowPlacementService.shared.calculateHUDFrame(mailFrame: frame), display: true, animate: false)
        }
        panel.orderFrontRegardless()
        if isUserInitiated && !isSettingsPresented { panel.makeKey() }
        isHUDVisible = true
        NotificationCenter.default.post(name: .hudVisibilityDidChange, object: true)
        if isUserInitiated && providedContent == nil {
            MailWatcherService.shared.notifyHUDShown()
            MailWatcherService.shared.requestSelectionSynchronization()
        }
    }

    public func updateFrameIfNeeded(mailFrame: CGRect) {
        guard isHUDVisible, !isSettingsPresented, let panel else { return }
        let target = WindowPlacementService.shared.calculateHUDFrame(mailFrame: mailFrame)
        if abs(panel.frame.origin.x - target.origin.x) > 2 || abs(panel.frame.origin.y - target.origin.y) > 2
            || abs(panel.frame.height - target.height) > 2 {
            panel.setFrame(target, display: true, animate: false)
        }
    }

    /// System hides preserve the result and user-dismissal state; explicit hides suppress later auto-shows.
    public func hide(isUserInitiated: Bool = false) {
        if isSettingsPresented { return }
        if isUserInitiated { onUserDismiss() }
        panel?.orderOut(nil)
        isHUDVisible = false
        NotificationCenter.default.post(name: .hudVisibilityDidChange, object: false)
    }

    public func toggle() {
        if isHUDVisible { hide(isUserInitiated: true) }
        else { show(snapToMail: settings.autoSnapToMailWindow) }
    }
}
