import Foundation
import AppKit

@MainActor
public final class MailWatcherService {
    public static let shared = MailWatcherService(settings: .shared, environment: .live)
    struct MailState { var running: Bool; var hidden: Bool }
    @MainActor struct Environment {
        var mailState: @MainActor () -> MailState
        var mailFrontmost: @MainActor () -> Bool
        var hudVisible: @MainActor () -> Bool
        var companionFocused: @MainActor () -> Bool
        var settingsOpen: @MainActor () -> Bool
        var primaryScreenHeight: @MainActor () -> CGFloat
        var readFrame: @Sendable (CGFloat) async -> CGRect?
        var selectedID: @Sendable () async -> String?
        var show: @MainActor (CGRect?) -> Void
        var hide: @MainActor () -> Void
        var snap: @MainActor (CGRect) -> Void
        var publishSelection: @MainActor (String?, Bool) -> Void

        static var live: Environment {
            Environment(mailState: {
                let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").first { !$0.isTerminated }
                return MailState(running: app != nil, hidden: app?.isHidden ?? false)
            }, mailFrontmost: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.mail" },
            hudVisible: { HUDWindowManager.shared.isHUDVisible },
            companionFocused: { HUDWindowManager.shared.isCompanionFocused },
            settingsOpen: { HUDWindowManager.shared.isSettingsPresented },
            primaryScreenHeight: { NSScreen.screens.first?.frame.height ?? 1080 },
            readFrame: { height in
                await Task.detached(priority: .utility) {
                    MailScriptService.shared.getMailWindowFrame(primaryScreenHeight: height)
                }.value
            }, selectedID: {
                await Task.detached(priority: .utility) { MailScriptService.shared.getSelectedMailIdentifier() }.value
            }, show: { frame in
                HUDWindowManager.shared.show(snapToMail: AppSettings.shared.autoSnapToMailWindow,
                                            mailFrame: frame, isUserInitiated: false)
            }, hide: { HUDWindowManager.shared.hide() },
            snap: { HUDWindowManager.shared.updateFrameIfNeeded(mailFrame: $0) },
            publishSelection: { id, synchronizeOnly in
                NotificationCenter.default.post(name: .mailSelectionDidChange, object: id,
                    userInfo: ["synchronizeOnly": synchronizeOnly])
            })
        }
    }

    private let settings: AppSettings
    private let environment: Environment
    private var pollTimer: Timer?
    private var delayedEvaluation: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var isObserving = false
    private var isStopped = false
    private var isEvaluating = false
    private var reevaluateRequested = false
    private var generation = 0
    private var userManuallyDismissedHUD = false
    private var manualPresentation = false
    private var lastSelectedMailId: String?
    private var hasSynchronizedSelection = false
    private var needsSelectionSync = false
    private var cachedMailFrame: CGRect?
    private var lastFrameCheck = Date.distantPast
    private var lastSelectionCheck = Date.distantPast

    init(settings: AppSettings, environment: Environment) {
        self.settings = settings
        self.environment = environment
    }

    public func notifyUserDismissedHUD() {
        userManuallyDismissedHUD = true
        manualPresentation = false
        needsSelectionSync = false
        generation += 1
    }

    /// Only an explicit menu/shortcut show clears dismissal, not Mail activation or auto-show.
    public func notifyHUDShown() {
        userManuallyDismissedHUD = false
        manualPresentation = true
        lastFrameCheck = .distantPast
        generation += 1
    }

    public func requestSelectionSynchronization() {
        needsSelectionSync = true
        lastFrameCheck = .distantPast
        evaluateState()
    }

    public func updateLastSelectedMailId(_ id: String?) { lastSelectedMailId = id }
    public var lastKnownReadingWindowFrame: CGRect? { cachedMailFrame }

    public func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        isStopped = false
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.workspaceChanged(note) }
            })
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluateState(delay: 0.15) }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    HUDWindowManager.shared.applyWindowPreferences()
                    self?.evaluateState()
                }
            })
        evaluateState()
        scheduleNextPoll()
    }

    public func stopObserving() {
        isObserving = false
        isStopped = true
        reevaluateRequested = false
        needsSelectionSync = false
        generation += 1
        pollTimer?.invalidate()
        pollTimer = nil
        delayedEvaluation?.cancel()
        delayedEvaluation = nil
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func workspaceChanged(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == "com.apple.mail" {
            lastFrameCheck = .distantPast
            if note.name == NSWorkspace.didHideApplicationNotification || note.name == NSWorkspace.didTerminateApplicationNotification {
                generation += 1
                cachedMailFrame = nil
                _ = applyState(frame: nil)
            }
        }
        // Includes switching to unrelated apps. Allow key-window/sheet focus to settle before hiding.
        evaluateState(delay: 0.15)
    }

    public func evaluateState(delay: TimeInterval = 0) {
        guard !isStopped else { return }
        delayedEvaluation?.cancel()
        delayedEvaluation = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.refresh()
        }
    }

    /// Single flight: neither window nor selected-ID Apple Events can accumulate behind the script gate.
    func refresh() async {
        guard !isStopped else { return }
        guard !isEvaluating else { reevaluateRequested = true; return }
        isEvaluating = true
        defer {
            isEvaluating = false
            if reevaluateRequested {
                reevaluateRequested = false
                evaluateState()
            }
        }
        if environment.settingsOpen() { _ = applyState(frame: cachedMailFrame); return }
        let app = environment.mailState()
        if !app.running || app.hidden {
            cachedMailFrame = nil
            _ = applyState(frame: nil)
            if needsSelectionSync && environment.hudVisible() {
                needsSelectionSync = false
                hasSynchronizedSelection = true
                environment.publishSelection(nil, true)
            }
            return
        }
        let relevant = environment.mailFrontmost() || environment.companionFocused()
            || settings.hudLinkageMode == .pinned || needsSelectionSync
        let shouldRead = !userManuallyDismissedHUD && relevant
            && (settings.autoLinkWithMailApp || environment.hudVisible())
        let interval: TimeInterval = environment.mailFrontmost() ? 0.5 : 1.5
        if shouldRead && Date().timeIntervalSince(lastFrameCheck) >= interval {
            let token = generation
            let frame = await environment.readFrame(environment.primaryScreenHeight())
            guard token == generation, !Task.isCancelled else { return }
            cachedMailFrame = frame
            lastFrameCheck = Date()
        }
        let decision = applyState(frame: cachedMailFrame)
        let explicit = needsSelectionSync
        if explicit && !settings.autoLinkWithMailApp && settings.autoSnapToMailWindow,
           environment.hudVisible(), let frame = cachedMailFrame { environment.snap(frame) }
        guard environment.hudVisible(), !environment.settingsOpen(), !userManuallyDismissedHUD,
              (explicit || (decision.shouldPollSelection && settings.followSelectedMail)),
              (explicit || Date().timeIntervalSince(lastSelectionCheck) >= 0.5) else { return }
        let currentApp = environment.mailState()
        guard currentApp.running && !currentApp.hidden else { return }
        let token = generation
        let id = await environment.selectedID()
        guard token == generation, !Task.isCancelled, environment.hudVisible(), !environment.settingsOpen(),
              (explicit || (environment.mailFrontmost() && settings.followSelectedMail)),
              environment.mailState().running, !environment.mailState().hidden else { return }
        lastSelectionCheck = Date()
        hasSynchronizedSelection = true
        needsSelectionSync = false
        if explicit || id != lastSelectedMailId {
            lastSelectedMailId = id
            environment.publishSelection(id, explicit)
        }
    }

    @discardableResult
    private func applyState(frame: CGRect?) -> MailLinkagePolicy.Decision {
        let app = environment.mailState()
        let state = MailLinkageSnapshot(enabled: settings.autoLinkWithMailApp, mode: settings.hudLinkageMode,
            mailRunning: app.running, mailHidden: app.hidden, hasReadingWindow: frame != nil,
            mailFrontmost: environment.mailFrontmost(), companionFocused: environment.companionFocused(),
            settingsOpen: environment.settingsOpen(), manuallyDismissed: userManuallyDismissedHUD,
            hudVisible: environment.hudVisible())
        // An explicit shortcut may open guidance with no Mail window; do not immediately hide it
        // while the user is interacting with that deliberately opened panel.
        let decision = manualPresentation && !userManuallyDismissedHUD && environment.companionFocused()
            && (!app.running || app.hidden || frame == nil)
            ? MailLinkagePolicy.Decision(visibility: .keep, shouldSnap: false, shouldPollSelection: false)
            : MailLinkagePolicy.decide(state)
        switch decision.visibility {
        case .show:
            environment.show(frame)
            // First display initializes the panel; later automatic reappearances honor follow-off.
            if settings.followSelectedMail || !hasSynchronizedSelection { needsSelectionSync = true }
        case .hide:
            if environment.hudVisible() { environment.hide() }
        case .keep: break
        }
        if decision.shouldSnap && settings.autoSnapToMailWindow, environment.hudVisible(), let frame {
            environment.snap(frame)
        }
        return decision
    }

    var pollingInterval: TimeInterval {
        let app = environment.mailState()
        if environment.settingsOpen() { return 1 }
        if !app.running || app.hidden { return 2 }
        return environment.mailFrontmost() || environment.companionFocused() ? 0.5 : 1.5
    }

    private func scheduleNextPoll() {
        guard isObserving else { return }
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollingInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                await self.refresh()
                self.scheduleNextPoll()
            }
        }
    }
}
