import AppKit
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?

    /// 系统翻译的会话宿主窗口（1×1、全透明、不吃鼠标事件）
    ///
    /// Apple 文档：`TranslationSession` 依附的视图一旦消失、或 source/target 变化，继续使用就会 `fatalError`。
    /// 所以会话宿主必须是**整个 App 生命周期都在**的窗口：不能挂在 HUD 上 —— 邮件 App 一关 HUD 就隐藏，
    /// 隐藏后的会话已经失效，再拿来翻译就是崩溃。
    private var translationSessionHostWindow: NSWindow?
    /// 宿主视图当前装载的目标语言；@AppStorage 写下来的语言一变就要重建视图
    private var translationSessionHostTarget: TargetLanguage?
    /// 目标语言变化的观察者（UserDefaults 变动 = @AppStorage 被改）
    private var targetLanguageObserver: NSObjectProtocol?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupGlobalShortcut()

        // 默认初始化窗口资源
        HUDWindowManager.shared.setupWindow()

        // 系统翻译的会话宿主：与 HUD 完全独立，不随「邮件」启闭
        setupTranslationSessionHost()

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
        HUDWindowManager.shared.show(snapToMail: AppSettings.shared.autoSnapToMailWindow)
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
                    HUDWindowManager.shared.show(snapToMail: AppSettings.shared.autoSnapToMailWindow)
                }
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.option) && event.charactersIgnoringModifiers?.lowercased() == "t" {
                Task { @MainActor in
                    HUDWindowManager.shared.show(snapToMail: AppSettings.shared.autoSnapToMailWindow)
                }
                return nil
            }
            return event
        }
    }

    // MARK: - 系统翻译会话宿主

    /// 装配 1×1 隐藏窗口作为 `TranslationSession` 的宿主，并活到 App 退出
    ///
    /// 这扇窗必须 `orderFront` 留在屏幕上：被 `orderOut` 的窗口 SwiftUI 会暂停更新，
    /// 会话就不会交出来。但它 1×1、全透明、不接收鼠标事件，用户看不见也点不到。
    /// 绝不在 Mail 隐藏 / 退出时关掉它。
    private func setupTranslationSessionHost() {
        #if canImport(Translation)
        guard #available(macOS 15.0, *), translationSessionHostWindow == nil else { return }

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // 关闭就等于让会话失效，而这扇窗不是给用户关的
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.ignoresMouseEvents = true
        hostWindow.isOpaque = false
        hostWindow.backgroundColor = .clear
        hostWindow.hasShadow = false
        hostWindow.isMovable = false
        hostWindow.isMovableByWindowBackground = false
        hostWindow.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        translationSessionHostWindow = hostWindow
        applyTranslationSessionHostTarget()
        hostWindow.orderFront(nil)

        // @AppStorage 的写入会落到 UserDefaults：改目标语言就等于换会话语言。
        // 不重建宿主视图的话，旧会话会一直拿着上一种目标语言（用它翻译只会产出错语言的译文）。
        targetLanguageObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyTranslationSessionHostTarget()
            }
        }
        #endif
    }

    /// 把宿主视图的目标语言对齐到当前设置，只在真的变了时重建（换 rootView，不换窗口）
    ///
    /// 换窗口会让旧会话失效不说，窗口本身还必须活到 App 退出；换 rootView 就会重新触发
    /// `.translationTask`，拿到与新语言对应的新会话。
    ///
    /// **顺序不能反**：先把 store 里那一代作废，再换 rootView。
    /// 反过来（先换视图、后作废）会让作废动作落到**新**会话头上：新会话被当场毙掉，
    /// 之后每次翻译都只能回退（静默失效，比崩溃更难查）。
    private func applyTranslationSessionHostTarget() {
        #if canImport(Translation)
        guard #available(macOS 15.0, *), let hostWindow = translationSessionHostWindow else { return }

        let target = AppSettings.shared.targetLanguage
        guard target != translationSessionHostTarget else { return }
        translationSessionHostTarget = target

        Task { @MainActor in
            await AppleTranslationSessionStore.shared.invalidate()
            self.installTranslationSessionHostView(target: target, in: hostWindow)
        }
        #endif
    }

    // 下面这个方法必须与上面那段一起待在 `#if canImport(Translation)` 里：
    // 它引用的 `TranslationSessionHostView` 本身只在 `canImport(Translation)` 时存在。
    // 少了这层守卫，在不提供 Translation 框架的 SDK 上会直接变成「找不到类型」的编译错误；
    // 这点只能靠「把 canImport 强制成 false 再编译一次」的探针才看得出来。
    #if canImport(Translation)
    /// 把宿主视图装进隐藏窗口（或只换 rootView）
    ///
    /// 单独抽出来是为了让「先作废旧会话、再装新视图」这个顺序在一处就看得见，
    /// 不依赖调用方记住两条语句的先后。
    ///
    /// 调用点已经做过 `if #available(macOS 15.0, *)`；这里再声明一次，让 macOS 14 目标也能静态可验。
    @available(macOS 15, *)
    private func installTranslationSessionHostView(target: TargetLanguage, in hostWindow: NSWindow) {
        let hostView = TranslationSessionHostView(target: target)
        if let hostingView = hostWindow.contentView as? NSHostingView<TranslationSessionHostView> {
            hostingView.rootView = hostView
        } else {
            hostWindow.contentView = NSHostingView(rootView: hostView)
        }
    }
    #endif

    public func applicationWillTerminate(_ notification: Notification) {
        MailWatcherService.shared.stopObserving()

        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let observer = targetLanguageObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        // 宿主窗口**不**在这里关：它要活到进程结束，关闭意味着让可能还在跑的翻译拿到失效会话
    }
}
