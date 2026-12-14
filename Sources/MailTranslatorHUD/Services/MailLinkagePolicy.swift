/// Pure snapshot of Mail, HUD, and settings state evaluated by `MailLinkagePolicy`.
internal struct MailLinkageSnapshot: Equatable, Sendable {
    internal var enabled: Bool
    internal var mode: HUDLinkageMode
    internal var mailRunning: Bool
    internal var mailHidden: Bool
    internal var hasReadingWindow: Bool
    internal var mailFrontmost: Bool
    internal var companionFocused: Bool
    internal var settingsOpen: Bool
    internal var manuallyDismissed: Bool
    internal var hudVisible: Bool

    internal init(
        enabled: Bool = true,
        mode: HUDLinkageMode = .reading,
        mailRunning: Bool = true,
        mailHidden: Bool = false,
        hasReadingWindow: Bool = true,
        mailFrontmost: Bool = true,
        companionFocused: Bool = false,
        settingsOpen: Bool = false,
        manuallyDismissed: Bool = false,
        hudVisible: Bool = false
    ) {
        self.enabled = enabled
        self.mode = mode
        self.mailRunning = mailRunning
        self.mailHidden = mailHidden
        self.hasReadingWindow = hasReadingWindow
        self.mailFrontmost = mailFrontmost
        self.companionFocused = companionFocused
        self.settingsOpen = settingsOpen
        self.manuallyDismissed = manuallyDismissed
        self.hudVisible = hudVisible
    }
}

/// Pure deterministic policy governing HUD visibility, snapping, and selection polling.
internal enum MailLinkagePolicy {
    internal enum Visibility: Equatable, Sendable {
        case show
        case hide
        case keep
    }

    internal struct Decision: Equatable, Sendable {
        internal let visibility: Visibility
        internal let shouldSnap: Bool
        internal let shouldPollSelection: Bool

        internal init(visibility: Visibility, shouldSnap: Bool, shouldPollSelection: Bool) {
            self.visibility = visibility
            self.shouldSnap = shouldSnap
            self.shouldPollSelection = shouldPollSelection
        }
    }

    /// Evaluates linkage rules in strict priority order without mutating external dismissal state.
    internal static func decide(_ state: MailLinkageSnapshot) -> Decision {
        // 1. Protect open settings even when Mail exits, hides, or linkage is disabled.
        if state.settingsOpen {
            return Decision(visibility: .keep, shouldSnap: false, shouldPollSelection: false)
        }

        // 2. When linkage is disabled, never alter visibility or snap; poll only for an active visible frontmost window.
        if !state.enabled {
            let canPoll = state.hudVisible
                && state.mailRunning
                && !state.mailHidden
                && state.hasReadingWindow
                && state.mailFrontmost
            return Decision(visibility: .keep, shouldSnap: false, shouldPollSelection: canPoll)
        }

        // 3. External manual dismissal keeps the HUD hidden until cleared outside this policy.
        if state.manuallyDismissed {
            return Decision(visibility: .hide, shouldSnap: false, shouldPollSelection: false)
        }

        // 4. Require Mail to be running, unhidden, and presenting a reading window.
        if !state.mailRunning || state.mailHidden || !state.hasReadingWindow {
            return Decision(visibility: .hide, shouldSnap: false, shouldPollSelection: false)
        }

        // 5. Reading mode hides when neither Mail nor the companion HUD holds focus.
        if state.mode == .reading && !state.mailFrontmost && !state.companionFocused {
            return Decision(visibility: .hide, shouldSnap: false, shouldPollSelection: false)
        }

        // 6. Otherwise show if hidden (or keep if already shown), snap, and poll when Mail is frontmost.
        return Decision(
            visibility: state.hudVisible ? .keep : .show,
            shouldSnap: true,
            shouldPollSelection: state.mailFrontmost
        )
    }
}
