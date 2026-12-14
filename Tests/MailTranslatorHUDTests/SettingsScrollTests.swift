import AppKit
import SwiftUI
import XCTest
@testable import MailTranslatorHUD

@MainActor
final class SettingsScrollTests: XCTestCase {
    func testAppleSettingsCanScrollWithinFixedWindow() async throws {
        try await assertScrollableSettings(provider: .appleSystem)
    }

    func testCustomProviderSettingsCanScrollWithinFixedWindow() async throws {
        try await assertScrollableSettings(provider: .custom)
    }

    /// Do not write the user's AppStorage preferences while exercising different layouts.
    private final class IsolatedSettings: AppSettings {
        private var selectedProvider: TranslationProvider
        init(provider: TranslationProvider) {
            selectedProvider = provider
            super.init()
        }
        override var provider: TranslationProvider {
            get { selectedProvider }
            set { selectedProvider = newValue }
        }
        override var apiKey: String {
            get { "" }
            set { }
        }
        override var apiEndpoint: String {
            get { "https://translator.invalid/v1" }
            set { }
        }
        override var modelName: String {
            get { "preview-model" }
            set { }
        }
    }

    private func assertScrollableSettings(provider: TranslationProvider) async throws {
        _ = NSApplication.shared
        let settings = IsolatedSettings(provider: provider)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 540),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SettingsView(settings: settings))
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        // Hidden, settings-only hosting: no HUD, Apple Mail, connection test, or translation.
        var scroll: NSScrollView?
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            scroll = descendants(NSScrollView.self, in: host).first {
                $0.hasVerticalScroller && ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height
            }
            if scroll != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let scrollView = try XCTUnwrap(scroll, "设置内容超出窗口后必须存在可纵向滚动的区域")
        let document = try XCTUnwrap(scrollView.documentView)
        let viewport = scrollView.contentView.bounds
        XCTAssertGreaterThan(document.frame.height, viewport.height)
        XCTAssertLessThan(viewport.height, host.bounds.height, "标题和底部操作区应在滚动区域之外")

        let maximumY = document.frame.height - viewport.height
        scrollView.contentView.scroll(to: NSPoint(x: viewport.origin.x, y: maximumY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(scrollView.contentView.bounds.minY, viewport.minY, "滚动位置必须实际改变")
        XCTAssertEqual(host.bounds.height, 540, accuracy: 1, "不能靠扩大窗口掩盖无法滚动的问题")
    }

    private func descendants<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        var result = (root as? View).map { [$0] } ?? []
        for child in root.subviews { result += descendants(type, in: child) }
        return result
    }
}
