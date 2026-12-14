import XCTest
@testable import MailTranslatorHUD

final class MailLinkagePolicyTests: XCTestCase {

    private struct Case {
        let name: String
        let snapshot: MailLinkageSnapshot
        let visibility: MailLinkagePolicy.Visibility
        let snap: Bool
        let poll: Bool
        let line: UInt

        init(_ name: String, _ snapshot: MailLinkageSnapshot, _ visibility: MailLinkagePolicy.Visibility,
             snap: Bool, poll: Bool, line: UInt = #line) {
            self.name = name
            self.snapshot = snapshot
            self.visibility = visibility
            self.snap = snap
            self.poll = poll
            self.line = line
        }
    }

    private func verify(_ cases: [Case], file: StaticString = #filePath) {
        for item in cases {
            let decision = MailLinkagePolicy.decide(item.snapshot)
            XCTAssertEqual(decision.visibility, item.visibility, "\(item.name) visibility", file: file, line: item.line)
            XCTAssertEqual(decision.shouldSnap, item.snap, "\(item.name) shouldSnap", file: file, line: item.line)
            XCTAssertEqual(decision.shouldPollSelection, item.poll, "\(item.name) shouldPollSelection", file: file, line: item.line)
            XCTAssertEqual(
                decision,
                MailLinkagePolicy.Decision(visibility: item.visibility, shouldSnap: item.snap, shouldPollSelection: item.poll),
                item.name, file: file, line: item.line
            )
        }
    }

    // MARK: - 1. Defaults & Normal Reading

    func testDefaultSnapshotPropertiesAndNormalReadingTransitions() {
        let snapshot = MailLinkageSnapshot()
        XCTAssertTrue(snapshot.enabled)
        XCTAssertEqual(snapshot.mode, .reading)
        XCTAssertTrue(snapshot.mailRunning)
        XCTAssertFalse(snapshot.mailHidden)
        XCTAssertTrue(snapshot.hasReadingWindow)
        XCTAssertTrue(snapshot.mailFrontmost)
        XCTAssertFalse(snapshot.companionFocused)
        XCTAssertFalse(snapshot.settingsOpen)
        XCTAssertFalse(snapshot.manuallyDismissed)
        XCTAssertFalse(snapshot.hudVisible)
        XCTAssertEqual(snapshot, MailLinkageSnapshot())
        XCTAssertNotEqual(snapshot, MailLinkageSnapshot(hudVisible: true))

        verify([
            Case("default hidden HUD shows, snaps, and polls", snapshot, .show, snap: true, poll: true),
            Case("already visible HUD keeps, snaps, and polls", MailLinkageSnapshot(hudVisible: true), .keep, snap: true, poll: true)
        ])
    }

    // MARK: - 2. Core Modes, Focus, Mail Lifecycle & Manual Dismissal

    func testCoreVisibilityAndModeCombinations() {
        verify([
            Case("reading + companion focus + hidden HUD",
                 MailLinkageSnapshot(mailFrontmost: false, companionFocused: true, hudVisible: false), .show, snap: true, poll: false),
            Case("reading + companion focus + visible HUD",
                 MailLinkageSnapshot(mailFrontmost: false, companionFocused: true, hudVisible: true), .keep, snap: true, poll: false),
            Case("reading + Mail frontmost + companion focus",
                 MailLinkageSnapshot(mailFrontmost: true, companionFocused: true, hudVisible: true), .keep, snap: true, poll: true),
            Case("reading background hides visible HUD",
                 MailLinkageSnapshot(mailFrontmost: false, companionFocused: false, hudVisible: true), .hide, snap: false, poll: false),
            Case("reading background stays hidden when HUD closed",
                 MailLinkageSnapshot(mailFrontmost: false, companionFocused: false, hudVisible: false), .hide, snap: false, poll: false),
            Case("pinned + Mail frontmost + hidden HUD",
                 MailLinkageSnapshot(mode: .pinned, hudVisible: false), .show, snap: true, poll: true),
            Case("pinned + Mail frontmost + visible HUD",
                 MailLinkageSnapshot(mode: .pinned, hudVisible: true), .keep, snap: true, poll: true),
            Case("pinned + background + hidden HUD shows without polling",
                 MailLinkageSnapshot(mode: .pinned, mailFrontmost: false, hudVisible: false), .show, snap: true, poll: false),
            Case("pinned + background + visible HUD keeps without polling",
                 MailLinkageSnapshot(mode: .pinned, mailFrontmost: false, hudVisible: true), .keep, snap: true, poll: false),
            Case("pinned + companion focus keeps without polling",
                 MailLinkageSnapshot(mode: .pinned, mailFrontmost: false, companionFocused: true, hudVisible: true), .keep, snap: true, poll: false),
            Case("reading + Mail not running hides",
                 MailLinkageSnapshot(mailRunning: false, companionFocused: true, hudVisible: true), .hide, snap: false, poll: false),
            Case("pinned + Mail not running hides",
                 MailLinkageSnapshot(mode: .pinned, mailRunning: false, hudVisible: true), .hide, snap: false, poll: false),
            Case("reading + Mail hidden hides",
                 MailLinkageSnapshot(mailHidden: true, hudVisible: true), .hide, snap: false, poll: false),
            Case("pinned + Mail hidden hides",
                 MailLinkageSnapshot(mode: .pinned, mailHidden: true, companionFocused: true, hudVisible: true), .hide, snap: false, poll: false),
            Case("reading + no reading window hides",
                 MailLinkageSnapshot(hasReadingWindow: false, hudVisible: true), .hide, snap: false, poll: false),
            Case("pinned + no reading window hides",
                 MailLinkageSnapshot(mode: .pinned, hasReadingWindow: false, hudVisible: true), .hide, snap: false, poll: false),
            Case("reading + manually dismissed hides",
                 MailLinkageSnapshot(manuallyDismissed: true, hudVisible: true), .hide, snap: false, poll: false),
            Case("pinned + manually dismissed + companion focus hides",
                 MailLinkageSnapshot(mode: .pinned, companionFocused: true, manuallyDismissed: true, hudVisible: true), .hide, snap: false, poll: false)
        ])
    }

    // MARK: - 3. Strict Priority Order (1 > 2 > 3 > 4 > 5 > 6)

    func testStrictRulePriorityOrder() {
        verify([
            Case("settingsOpen overrides disabled polling gates",
                 MailLinkageSnapshot(enabled: false, settingsOpen: true, hudVisible: true), .keep, snap: false, poll: false),
            Case("settingsOpen overrides manuallyDismissed",
                 MailLinkageSnapshot(settingsOpen: true, manuallyDismissed: true, hudVisible: true), .keep, snap: false, poll: false),
            Case("settingsOpen protects when Mail exits",
                 MailLinkageSnapshot(mailRunning: false, mailFrontmost: false, settingsOpen: true, hudVisible: true), .keep, snap: false, poll: false),
            Case("settingsOpen protects when Mail hidden or windowless",
                 MailLinkageSnapshot(mailHidden: true, hasReadingWindow: false, settingsOpen: true, hudVisible: true), .keep, snap: false, poll: false),
            Case("settingsOpen protects reading background without showing hidden HUD",
                 MailLinkageSnapshot(mailFrontmost: false, settingsOpen: true, hudVisible: false), .keep, snap: false, poll: false),
            Case("disabled overrides manuallyDismissed when HUD hidden",
                 MailLinkageSnapshot(enabled: false, manuallyDismissed: true, hudVisible: false), .keep, snap: false, poll: false),
            Case("disabled overrides manuallyDismissed and polls if gates true",
                 MailLinkageSnapshot(enabled: false, manuallyDismissed: true, hudVisible: true), .keep, snap: false, poll: true),
            Case("disabled overrides Mail not running (never hides)",
                 MailLinkageSnapshot(enabled: false, mailRunning: false, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled overrides Mail hidden and no reading window",
                 MailLinkageSnapshot(enabled: false, mailHidden: true, hasReadingWindow: false, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled overrides reading background",
                 MailLinkageSnapshot(enabled: false, mailFrontmost: false, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled never shows hidden HUD",
                 MailLinkageSnapshot(enabled: false, hudVisible: false), .keep, snap: false, poll: false),
            Case("manuallyDismissed overrides active pinned state",
                 MailLinkageSnapshot(mode: .pinned, companionFocused: true, manuallyDismissed: true, hudVisible: false), .hide, snap: false, poll: false),
            Case("not running overrides pinned companion focus",
                 MailLinkageSnapshot(mode: .pinned, mailRunning: false, companionFocused: true, hudVisible: true), .hide, snap: false, poll: false),
            Case("no reading window overrides pinned companion focus",
                 MailLinkageSnapshot(mode: .pinned, hasReadingWindow: false, companionFocused: true, hudVisible: true), .hide, snap: false, poll: false)
        ])
    }

    // MARK: - 4. Disabled Mode Polling Gates

    func testDisabledPollingGates() {
        verify([
            Case("disabled reading: all 5 gates true enables polling",
                 MailLinkageSnapshot(enabled: false, mode: .reading, hudVisible: true), .keep, snap: false, poll: true),
            Case("disabled pinned: all 5 gates true enables polling",
                 MailLinkageSnapshot(enabled: false, mode: .pinned, hudVisible: true), .keep, snap: false, poll: true),
            Case("disabled gate 1 fails: hudVisible false",
                 MailLinkageSnapshot(enabled: false, hudVisible: false), .keep, snap: false, poll: false),
            Case("disabled gate 2 fails: mailRunning false",
                 MailLinkageSnapshot(enabled: false, mailRunning: false, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled gate 3 fails: mailHidden true",
                 MailLinkageSnapshot(enabled: false, mailHidden: true, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled gate 4 fails: hasReadingWindow false",
                 MailLinkageSnapshot(enabled: false, hasReadingWindow: false, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled gate 5 fails: mailFrontmost false",
                 MailLinkageSnapshot(enabled: false, mailFrontmost: false, hudVisible: true), .keep, snap: false, poll: false),
            Case("disabled gate 5 fails even when companionFocused true",
                 MailLinkageSnapshot(enabled: false, mailFrontmost: false, companionFocused: true, hudVisible: true), .keep, snap: false, poll: false)
        ])
    }

    // MARK: - 5. External Dismissal Lifecycle

    func testManualDismissalRemainsDeterministicAcrossTransitions() {
        let initial = MailLinkageSnapshot(manuallyDismissed: true, hudVisible: false)
        let mailAbsent = MailLinkageSnapshot(
            mode: .pinned, mailRunning: false, hasReadingWindow: false,
            mailFrontmost: false, manuallyDismissed: true, hudVisible: false
        )
        let mailReturned = MailLinkageSnapshot(
            mode: .reading, mailRunning: true, hasReadingWindow: true,
            mailFrontmost: true, manuallyDismissed: true, hudVisible: false
        )

        verify([
            Case("initial manual dismissal hides", initial, .hide, snap: false, poll: false),
            Case("dismissal while Mail absent still hides", mailAbsent, .hide, snap: false, poll: false),
            Case("dismissal stays active until cleared externally", mailReturned, .hide, snap: false, poll: false)
        ])
        XCTAssertTrue(mailReturned.manuallyDismissed)
    }
}
