import AppKit
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupGlobalShortcut()

        // 默认初始化窗口资源
        HUDWindowManager.shared.setupWindow()

        // 开启随「邮件」应用联动观察器
        MailWatcherService.shared.startObserving()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "envelope.badge.shield.half.filled", accessibilityDescription: "Mail Translator")
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            showContextMenu()
        } else {
            HUDWindowManager.shared.toggle()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()

        let translateItem = NSMenuItem(title: "翻译当前邮件 (⌥+T)", action: #selector(triggerTranslate), keyEquivalent: "t")
        translateItem.keyEquivalentModifierMask = [.option]
        translateItem.target = self
        menu.addItem(translateItem)

        let toggleItem = NSMenuItem(title: "显示/隐藏悬浮面板", action: #selector(toggleHUD), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(NSMenuItem.separator())

        let aboutItem = NSMenuItem(title: "关于 Mail Translator HUD", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func triggerTranslate() {
        HUDWindowManager.shared.show(snapToMail: true)
    }

    @objc private func toggleHUD() {
        HUDWindowManager.shared.toggle()
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - 快捷键监听 (Option + T)
    private func setupGlobalShortcut() {
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.option) && event.charactersIgnoringModifiers?.lowercased() == "t" {
                Task { @MainActor in
                    HUDWindowManager.shared.show(snapToMail: true)
                }
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.option) && event.charactersIgnoringModifiers?.lowercased() == "t" {
                Task { @MainActor in
                    HUDWindowManager.shared.show(snapToMail: true)
                }
                return nil
            }
            return event
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        MailWatcherService.shared.stopObserving()

        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}
