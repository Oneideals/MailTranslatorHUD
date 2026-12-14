import AppKit
import SwiftUI
import XCTest
@testable import MailTranslatorHUD

@MainActor
final class LinkageTestSettings: AppSettings {
    var automatic = true
    var mode = HUDLinkageMode.reading
    var follow = true
    var snap = true
    var onTop = true
    override var autoLinkWithMailApp: Bool { get { automatic } set { automatic = newValue } }
    override var hudLinkageMode: HUDLinkageMode { get { mode } set { mode = newValue } }
    override var followSelectedMail: Bool { get { follow } set { follow = newValue } }
    override var autoSnapToMailWindow: Bool { get { snap } set { snap = newValue } }
    override var keepWindowOnTop: Bool { get { onTop } set { onTop = newValue } }
}

@MainActor
final class MailWatcherInteractionTests: XCTestCase {
    @MainActor private final class Fixture {
        let settings = LinkageTestSettings()
        let log = Stage2Log()
        var running = true, hidden = false, front = true, visible = false, focused = false, editing = false
        var id: String? = "first"
        var frame: CGRect? = CGRect(x: 100, y: 100, width: 800, height: 600)
        var environment: MailWatcherService.Environment {
            MailWatcherService.Environment(mailState: { .init(running: self.running, hidden: self.hidden) },
                mailFrontmost: { self.front }, hudVisible: { self.visible }, companionFocused: { self.focused },
                settingsOpen: { self.editing }, primaryScreenHeight: { 1080 },
                readFrame: { _ in await MainActor.run { self.log.add("frame"); return self.frame } },
                selectedID: { await MainActor.run { self.log.add("selection"); return self.id } },
                show: { _ in self.visible = true; self.log.add("show") },
                hide: { self.visible = false; self.log.add("hide") }, snap: { _ in self.log.add("snap") },
                publishSelection: { id, sync in self.log.add("mail:\(id ?? "nil"):\(sync)") })
        }
        func watcher() -> MailWatcherService { MailWatcherService(settings: settings, environment: environment) }
    }

    func testReadingCompanionHidesInBackgroundAndResynchronizesOnReturn() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertEqual(f.log.all.filter { $0 == "mail:first:true" }.count, 1)
        f.front = false
        await service.refresh()
        XCTAssertFalse(f.visible)
        XCTAssertEqual(f.log.all.filter { $0 == "selection" }.count, 1)
        f.front = true
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertEqual(f.log.all.filter { $0 == "show" }.count, 2)
    }

    func testManualDismissalSurvivesFocusChangesAndMailRestart() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        await service.refresh()
        service.notifyUserDismissedHUD(); f.visible = false
        f.front = false; await service.refresh()
        f.front = true; await service.refresh()
        f.running = false; await service.refresh()
        f.running = true; await service.refresh()
        XCTAssertFalse(f.visible)
        XCTAssertEqual(f.log.all.filter { $0 == "show" }.count, 1)
        service.notifyHUDShown()
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertEqual(f.log.all.filter { $0 == "show" }.count, 2)
    }

    func testSettingsProtectVisibilityAndStopAllQueriesEvenIfMailExits() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        f.visible = true; f.editing = true; f.front = false; f.running = false
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertTrue(f.log.all.isEmpty)
        f.editing = false
        await service.refresh()
        XCTAssertFalse(f.visible)
        XCTAssertEqual(f.log.all, ["hide"])
    }

    func testPinnedBackgroundKeepsWindowWithoutPollingSelection() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        f.settings.mode = .pinned; f.front = false; f.visible = true
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertFalse(f.log.all.contains("selection"))
        XCTAssertEqual(service.pollingInterval, 1.5)
        f.hidden = true; await service.refresh()
        XCTAssertFalse(f.visible)
        XCTAssertEqual(service.pollingInterval, 2)
    }

    func testFollowSelectionCanBeDisabledIndependently() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        f.settings.follow = false
        await service.refresh() // The first show still synchronizes once.
        f.id = "second"
        await service.refresh()
        XCTAssertEqual(f.log.all.filter { $0 == "selection" }.count, 1)
        service.requestSelectionSynchronization()
        await service.refresh()
        XCTAssertTrue(f.log.all.contains("mail:second:true"))
    }

    func testDisabledFollowingRetainsSelectionAcrossAutomaticReappearance() async {
        for initialID in [String?("first"), nil] {
            let f = Fixture(), service = f.watcher()
            defer { service.stopObserving() }
            f.settings.follow = false; f.id = initialID
            await service.refresh()
            f.front = false; await service.refresh()
            f.id = "second"; f.front = true; await service.refresh()
            XCTAssertTrue(f.visible)
            XCTAssertEqual(f.log.all.filter { $0 == "selection" }.count, 1)
            XCTAssertFalse(f.log.all.contains("mail:second:true"))
            service.requestSelectionSynchronization(); await service.refresh()
            XCTAssertTrue(f.log.all.contains("mail:second:true"))
        }
    }

    func testExplicitOpeningWithoutMailKeepsGuidanceVisible() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        f.running = false; f.visible = true; f.focused = true
        service.notifyHUDShown()
        service.requestSelectionSynchronization()
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertTrue(f.log.all.contains("mail:nil:true"))
        XCTAssertFalse(f.log.all.contains("frame"))
    }

    func testManualOpenStillSnapsOnceWhenAutomaticVisibilityIsDisabled() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        f.settings.automatic = false; f.visible = true; f.front = false
        service.notifyHUDShown(); service.requestSelectionSynchronization()
        await service.refresh()
        XCTAssertTrue(f.visible)
        XCTAssertEqual(f.log.all.filter { $0 == "snap" }.count, 1)
        XCTAssertTrue(f.log.all.contains("mail:first:true"))
    }

    func testNoReadingWindowDoesNotAutoShowOrFetchSelection() async {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        f.frame = nil
        await service.refresh()
        XCTAssertFalse(f.visible)
        XCTAssertEqual(f.log.all, ["frame"])
    }

    func testInFlightWindowQueryIsSingleFlightAndCannotUndoDismissal() async {
        let f = Fixture(), gate = Stage2Gate(), started = expectation(description: "frame query")
        var environment = f.environment
        environment.readFrame = { _ in
            await MainActor.run { f.log.add("frame-start"); started.fulfill() }
            await gate.wait()
            return CGRect(x: 100, y: 100, width: 800, height: 600)
        }
        let service = MailWatcherService(settings: f.settings, environment: environment)
        defer { service.stopObserving(); Task { await gate.open() } }
        let task = Task { await service.refresh() }
        await fulfillment(of: [started], timeout: 2)
        await service.refresh()
        service.notifyUserDismissedHUD()
        await gate.open(); await task.value
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(f.visible)
        XCTAssertEqual(f.log.all, ["frame-start"])
    }

    func testLateSelectionResultAfterLeavingMailIsDiscarded() async {
        let f = Fixture(), gate = Stage2Gate(), started = expectation(description: "selection query")
        f.visible = true
        var environment = f.environment
        environment.selectedID = {
            await MainActor.run { f.log.add("selection-start"); started.fulfill() }
            await gate.wait(); return "late"
        }
        let service = MailWatcherService(settings: f.settings, environment: environment)
        defer { service.stopObserving(); Task { await gate.open() } }
        let task = Task { await service.refresh() }
        await fulfillment(of: [started], timeout: 2)
        f.front = false
        await service.refresh()
        await gate.open(); await task.value
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(f.visible)
        XCTAssertFalse(f.log.all.contains { $0.hasPrefix("mail:") })
        XCTAssertEqual(f.log.all.filter { $0 == "selection-start" }.count, 1)
    }

    func testRepeatedSelectionDoesNotPublishDuplicatesAndClearingSelectionDoes() async throws {
        let f = Fixture(), service = f.watcher()
        defer { service.stopObserving() }
        await service.refresh()
        try await Task.sleep(nanoseconds: 520_000_000)
        await service.refresh()
        XCTAssertEqual(f.log.all.filter { $0.hasPrefix("mail:") }.count, 1)
        f.id = nil
        try await Task.sleep(nanoseconds: 520_000_000)
        await service.refresh()
        XCTAssertTrue(f.log.all.contains("mail:nil:false"))
    }

    func testReadingWindowScriptExcludesComposeAndMinimizedWindowsAndValidatesBounds() {
        XCTAssertTrue(MailScriptService.readingWindowScript.contains("message viewers"))
        XCTAssertTrue(MailScriptService.readingWindowScript.contains("miniaturized"))
        XCTAssertFalse(MailScriptService.readingWindowScript.contains("windows whose visible"))
        XCTAssertEqual(MailScriptService.readingWindowFrame(from: "100,50,900,650", primaryScreenHeight: 1080),
                       CGRect(x: 100, y: 430, width: 800, height: 600))
        for invalid in ["ERROR:NO_WINDOW", "", "0,,900,600", "0,0,nan,600", "0,0,40,40", "100,100,0,0"] {
            XCTAssertNil(MailScriptService.readingWindowFrame(from: invalid, primaryScreenHeight: 1080))
        }
    }

    func testNativeCloseAndCustomHideShareDismissalIntent() throws {
        _ = NSApplication.shared
        let settings = LinkageTestSettings(), log = Stage2Log()
        let manager = HUDWindowManager(settings: settings, contentView: AnyView(Color.clear), onUserDismiss: { log.add("dismiss") })
        manager.show(snapToMail: false, isUserInitiated: false)
        let panel = try XCTUnwrap(manager.windowForTesting)
        defer { manager.hide() }
        manager.hide(isUserInitiated: true)
        XCTAssertEqual(log.all, ["dismiss"])
        manager.show(snapToMail: false, isUserInitiated: false)
        panel.close()
        XCTAssertFalse(manager.isHUDVisible)
        XCTAssertEqual(log.all, ["dismiss", "dismiss"])
    }

    func testWindowLevelPreferenceAndSettingsProtectionUseNativePanel() throws {
        _ = NSApplication.shared
        let settings = LinkageTestSettings()
        settings.onTop = false
        let manager = HUDWindowManager(settings: settings, contentView: AnyView(Color.clear))
        manager.setupWindow()
        let panel = try XCTUnwrap(manager.windowForTesting)
        defer { manager.setSettingsPresented(false); manager.hide(); panel.close() }
        XCTAssertEqual(panel.level, .normal)
        XCTAssertFalse(panel.isFloatingPanel)
        settings.onTop = true; manager.applyWindowPreferences()
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.isFloatingPanel)
        manager.show(snapToMail: false, isUserInitiated: false)
        XCTAssertFalse(panel.isKeyWindow, "自动显示不能抢键盘焦点")
        manager.show(snapToMail: false, isUserInitiated: true)
        XCTAssertTrue(manager.isCompanionFocused, "主动打开后应允许在 HUD 内继续操作")
        let frame = panel.frame
        manager.setSettingsPresented(true)
        manager.updateFrameIfNeeded(mailFrame: CGRect(x: 500, y: 200, width: 700, height: 400))
        manager.hide()
        XCTAssertEqual(panel.frame, frame)
        XCTAssertTrue(manager.isHUDVisible)
        manager.setSettingsPresented(false); manager.hide()
        XCTAssertFalse(manager.isHUDVisible)
    }
}
