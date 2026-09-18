import Foundation
import AppKit

@MainActor
public final class MailWatcherService {
    public static let shared = MailWatcherService()

    private var pollTimer: Timer?
    private var isObserving: Bool = false
    private let mailBundleId = "com.apple.mail"

    /// 用户在当前邮件会话中是否主动关闭了浮窗。若为 true，在邮件窗口依然开启时不强行重新弹窗
    private var userManuallyDismissedHUD: Bool = false

    private init() {}

    /// 标记用户主动关闭浮窗
    public func notifyUserDismissedHUD() {
        userManuallyDismissedHUD = true
    }

    /// 标记浮窗已被主动呈现
    public func notifyHUDShown() {
        userManuallyDismissedHUD = false
    }

    /// 启动 Mail.app 联动观察器
    public func startObserving() {
        guard !isObserving else { return }
        isObserving = true

        let center = NSWorkspace.shared.notificationCenter

        // 1. Mail 启动
        center.addObserver(
            self,
            selector: #selector(handleAppLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )

        // 2. Mail 成为活跃应用（点击 Dock 图标、聚焦激活）
        center.addObserver(
            self,
            selector: #selector(handleAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        // 3. Mail 离开前台（辅助状态监测）
        center.addObserver(
            self,
            selector: #selector(handleAppDeactivated(_:)),
            name: NSWorkspace.didDeactivateApplicationNotification,
            object: nil
        )

        // 4. Mail 完全退出 (⌘+Q / 进程终止)
        center.addObserver(
            self,
            selector: #selector(handleAppTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        // 5. Mail 隐藏 (⌘+H)
        center.addObserver(
            self,
            selector: #selector(handleAppHidden(_:)),
            name: NSWorkspace.didHideApplicationNotification,
            object: nil
        )

        // 6. Mail 解除隐藏
        center.addObserver(
            self,
            selector: #selector(handleAppUnhidden(_:)),
            name: NSWorkspace.didUnhideApplicationNotification,
            object: nil
        )

        // 启动高速轻量轮询（200ms 周期，彻底消除慢半拍，实现人眼无感的即时同步）
        startSmartPolling()

        // 启动时初次检查 (零延时直接检查)
        evaluateState(delay: 0.0)
    }

    public func stopObserving() {
        guard isObserving else { return }
        isObserving = false
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopSmartPolling()
    }

    // MARK: - 系统通知事件响应 (零延迟即时分发)

    @objc private func handleAppLaunched(_ notification: Notification) {
        guard isTargetMail(notification) else { return }
        userManuallyDismissedHUD = false
        evaluateState(delay: 0.0)
        evaluateState(delay: 0.15)
        evaluateState(delay: 0.4)
    }

    @objc private func handleAppActivated(_ notification: Notification) {
        guard isTargetMail(notification) else { return }
        userManuallyDismissedHUD = false
        // 0 延时即刻弹出，消除慢半拍现象
        evaluateState(delay: 0.0)
        evaluateState(delay: 0.1)
    }

    @objc private func handleAppDeactivated(_ notification: Notification) {
        guard isTargetMail(notification) else { return }
        evaluateState(delay: 0.0)
    }

    @objc private func handleAppTerminated(_ notification: Notification) {
        guard isTargetMail(notification) else { return }
        forceCloseHUD()
    }

    @objc private func handleAppHidden(_ notification: Notification) {
        guard isTargetMail(notification) else { return }
        forceCloseHUD()
    }

    @objc private func handleAppUnhidden(_ notification: Notification) {
        guard isTargetMail(notification) else { return }
        userManuallyDismissedHUD = false
        evaluateState(delay: 0.0)
        evaluateState(delay: 0.1)
    }

    private func isTargetMail(_ notification: Notification) -> Bool {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == mailBundleId {
            return true
        }
        if let bundleId = notification.userInfo?["NSApplicationBundleIdentifier"] as? String,
           bundleId == mailBundleId {
            return true
        }
        return false
    }

    // MARK: - 核心联动状态判决器

    /// 评估当前 Mail.app 的真实窗口状态并同步浮窗显示/隐藏
    public func evaluateState(delay: TimeInterval = 0.0) {
        guard AppSettings.shared.autoLinkWithMailApp else { return }

        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.performStateEvaluation()
            }
        } else {
            performStateEvaluation()
        }
    }

    private func performStateEvaluation() {
        guard AppSettings.shared.autoLinkWithMailApp else { return }

        // 1. 如果 Mail 没运行，浮窗坚决隐藏，并重置手动关闭标记
        guard MailScriptService.shared.isMailRunning() else {
            if HUDWindowManager.shared.isHUDVisible {
                HUDWindowManager.shared.hide(isUserInitiated: false)
            }
            userManuallyDismissedHUD = false
            return
        }

        // 2. 检查 Mail 是否有真实可见的主窗口
        let mailFrame = MailScriptService.shared.getMailWindowFrame()
        let hasVisibleWindow = (mailFrame != nil)

        if hasVisibleWindow, let mailRect = mailFrame {
            // 邮件窗口可见：
            if !HUDWindowManager.shared.isHUDVisible {
                // 若浮窗未显示且用户没有主动关闭，立刻以 0 延迟弹出
                if !userManuallyDismissedHUD {
                    HUDWindowManager.shared.show(snapToMail: AppSettings.shared.autoSnapToMailWindow)
                }
            } else if AppSettings.shared.autoSnapToMailWindow {
                // 若浮窗已在显示，实时紧密跟随吸附位置与高度对齐（无动画瞬时跟随）
                HUDWindowManager.shared.updateFrameIfNeeded(mailFrame: mailRect)
            }
        } else {
            // 邮件窗口已全部关闭（用户按红叉或 ⌘+W）：浮窗立即同步收起
            if HUDWindowManager.shared.isHUDVisible {
                HUDWindowManager.shared.hide(isUserInitiated: false)
            }
            userManuallyDismissedHUD = false
        }
    }

    private func forceCloseHUD() {
        guard AppSettings.shared.autoLinkWithMailApp else { return }
        userManuallyDismissedHUD = false
        HUDWindowManager.shared.hide(isUserInitiated: false)
    }

    // MARK: - 常驻高速轻量轮询 (200ms 周期，人眼无感实时同步)

    private var lastSelectedMailId: String? = nil
    private var selectionPollCounter: Int = 0

    /// 同步当前已翻译邮件的 ID，防止重复触发
    public func updateLastSelectedMailId(_ id: String?) {
        lastSelectedMailId = id
    }

    private func startSmartPolling() {
        pollTimer?.invalidate()
        // 200ms 轻量内存轮询，瞬时捕获红叉/⌘+W关闭及新窗口开启
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.evaluateState()
                self.checkMailSelectionChange()
            }
        }
    }

    private func checkMailSelectionChange() {
        guard HUDWindowManager.shared.isHUDVisible else {
            lastSelectedMailId = nil
            return
        }

        // 降频控制：每 2 次 tick (400ms) 检查一次邮件选中变化
        selectionPollCounter += 1
        if selectionPollCounter < 2 { return }
        selectionPollCounter = 0

        // 异步后台查询邮件 ID，杜绝阻塞主线程
        Task.detached(priority: .utility) { [weak self] in
            let currentId = MailScriptService.shared.getSelectedMailIdentifier()
            await MainActor.run { [weak self] in
                guard let self = self, HUDWindowManager.shared.isHUDVisible else { return }
                if let currentId = currentId, currentId != self.lastSelectedMailId {
                    self.lastSelectedMailId = currentId
                    NotificationCenter.default.post(
                        name: .mailSelectionDidChange,
                        object: currentId
                    )
                }
            }
        }
    }

    private func stopSmartPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        lastSelectedMailId = nil
    }
}
