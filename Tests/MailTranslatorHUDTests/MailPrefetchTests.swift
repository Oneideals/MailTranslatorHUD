import Foundation
import XCTest
@testable import MailTranslatorHUD

@MainActor
final class MailPrefetchTests: XCTestCase {
    private func message(_ id: String, content: String = "Please review the budget.") -> EmailMessage {
        EmailMessage(id: id, subject: "Test", sender: "", date: "", rawContent: content)
    }
    private func defaults() -> (UserDefaults, String) {
        let name = "MailTranslatorHUD.prefetch-test." + UUID().uuidString
        return (UserDefaults(suiteName: name)!, name)
    }
    private func key(_ mail: EmailMessage, config: TranslationConfig) -> String {
        MailCacheService.makeCacheKey(mailId: mail.id, content: mail.rawContent, targetLang: .zhHans,
                                     fingerprint: TranslationFingerprint(config: config))
    }
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "未及时达到预期状态")
    }
    func testDisabledPrefetchDoesNotReadUnopenedMailOrSendRequests() {
        let log = Stage2Log(), config = Stage2Fixtures.config()
        let (defaults, name) = defaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let service = TranslationService(dataTask: { _ in XCTFail("默认关闭不能发请求"); throw LLMError.emptyContent })
        let controller = MailPrefetchController(service: service, defaults: defaults, neighbors: { _, _ in log.add("read"); return [] })
        controller.schedule(after: "selected", enabled: false, targetLang: .zhHans, config: config, dailyLimit: 10)
        XCTAssertTrue(log.all.isEmpty)
    }
    func testPrefetchEnforcesDailyBudgetAndDoesNotGenerateSummary() async throws {
        let (defaults, name) = defaults(), config = Stage2Fixtures.config(), log = Stage2Log()
        let first = message(UUID().uuidString), second = message(UUID().uuidString)
        let service = TranslationService(dataTask: { request in
            log.add("request")
            return try Stage2Fixtures.batchResponse(request)
        }, runtime: ProviderRuntime())
        let controller = MailPrefetchController(service: service, defaults: defaults, neighbors: { _, limit in
            XCTAssertEqual(limit, 1)
            return [first, second]
        })
        defer {
            controller.stop(); defaults.removePersistentDomain(forName: name)
            MailCacheService.shared.delete(key: key(first, config: config))
            MailCacheService.shared.delete(key: key(second, config: config))
        }
        controller.schedule(after: "selected", enabled: true, targetLang: .zhHans, config: config, dailyLimit: 1)
        try await waitFor { MailCacheService.shared.get(key: key(first, config: config)) != nil }
        XCTAssertEqual(log.all.count, 1)
        XCTAssertNil(MailCacheService.shared.get(key: key(second, config: config)))
        XCTAssertEqual(defaults.integer(forKey: "MailTranslatorHUD.prefetchBudgetCount"), 1)
        controller.schedule(after: "selected", enabled: true, targetLang: .zhHans, config: config, dailyLimit: 1)
        // 等待真正的后台闲置防抖周期，确认预算已满后不会读取或请求。
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(log.all.count, 1)
    }
    func testPrefetchSkipsSelectedAndChineseMail() async throws {
        let (defaults, name) = defaults(), config = Stage2Fixtures.config(), read = expectation(description: "neighbors read")
        let chinese = message("chinese", content: "这是一封中文邮件，请查看预算并确认，谢谢。")
        let service = TranslationService(dataTask: { _ in XCTFail("免翻译邮件不得发请求"); throw LLMError.emptyContent })
        let controller = MailPrefetchController(service: service, defaults: defaults, neighbors: { _, _ in
            read.fulfill()
            return [self.message("selected"), chinese]
        })
        defer { controller.stop(); defaults.removePersistentDomain(forName: name) }
        controller.schedule(after: "selected", enabled: true, targetLang: .zhHans, config: config, dailyLimit: 10)
        await fulfillment(of: [read], timeout: 2)
        XCTAssertEqual(defaults.integer(forKey: "MailTranslatorHUD.prefetchBudgetCount"), 0)
    }
    func testPrefetchSkipsOversizedMailWithoutConsumingBudget() async throws {
        let (defaults, name) = defaults(), config = Stage2Fixtures.config()
        let oversized = message("oversized", content: String(repeating: "x", count: 20_001))
        let read = expectation(description: "neighbors read")
        let service = TranslationService(dataTask: { _ in XCTFail("超长邮件不得后台发送"); throw LLMError.emptyContent })
        let controller = MailPrefetchController(service: service, defaults: defaults, neighbors: { _, _ in
            read.fulfill(); return [oversized]
        })
        defer { controller.stop(); defaults.removePersistentDomain(forName: name) }
        controller.schedule(after: "selected", enabled: true, targetLang: .zhHans, config: config, dailyLimit: 10)
        await fulfillment(of: [read], timeout: 2)
        XCTAssertEqual(defaults.integer(forKey: "MailTranslatorHUD.prefetchBudgetCount"), 0)
    }

    func testCancellingDuringNeighborReadDoesNotConsumeBudgetOrSendRequest() async throws {
        let (defaults, name) = defaults(), config = Stage2Fixtures.config(), gate = Stage2Gate()
        let started = expectation(description: "neighbor read started"), requests = Stage2Log()
        let mail = message("neighbor")
        let service = TranslationService(dataTask: { _ in requests.add("request"); throw LLMError.emptyContent })
        let controller = MailPrefetchController(service: service, defaults: defaults, neighbors: { _, _ in
            started.fulfill()
            await gate.wait()
            return [mail]
        })
        defer { controller.stop(); defaults.removePersistentDomain(forName: name); Task { await gate.open() } }
        controller.schedule(after: "selected", enabled: true, targetLang: .zhHans, config: config, dailyLimit: 10)
        await fulfillment(of: [started], timeout: 2)
        controller.stop()
        await gate.open()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(requests.all.isEmpty)
        XCTAssertEqual(defaults.integer(forKey: "MailTranslatorHUD.prefetchBudgetCount"), 0)
    }

    func testForegroundPreemptionCancelsPrefetchWithoutCachingIt() async throws {
        let (defaults, name) = defaults(), config = Stage2Fixtures.config(), mail = message(UUID().uuidString)
        let started = expectation(description: "request started"), cancelled = expectation(description: "request cancelled")
        let service = TranslationService(dataTask: { request in
            try await withTaskCancellationHandler {
                started.fulfill()
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return try Stage2Fixtures.batchResponse(request)
            } onCancel: { cancelled.fulfill() }
        }, runtime: ProviderRuntime())
        let controller = MailPrefetchController(service: service, defaults: defaults, neighbors: { _, _ in [mail] })
        defer { controller.stop(); defaults.removePersistentDomain(forName: name); MailCacheService.shared.delete(key: key(mail, config: config)) }
        controller.schedule(after: "selected", enabled: true, targetLang: .zhHans, config: config, dailyLimit: 10)
        await fulfillment(of: [started], timeout: 2)
        controller.stop()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertNil(MailCacheService.shared.get(key: key(mail, config: config)))
    }
}
