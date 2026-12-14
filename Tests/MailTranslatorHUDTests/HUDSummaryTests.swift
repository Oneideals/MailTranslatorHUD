import Foundation
import XCTest
import MailTranslatorHUD

@MainActor
final class HUDSummaryTests: XCTestCase {
    private actor Gate {
        private var isOpen = false
        private var continuations: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { continuations.append($0) }
        }
        func open() {
            isOpen = true
            for continuation in continuations { continuation.resume() }
            continuations.removeAll()
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var summaries = 0
        func addSummary() { lock.lock(); defer { lock.unlock() }; summaries += 1 }
        var count: Int { lock.lock(); defer { lock.unlock() }; return summaries }
    }

    nonisolated private static func isSummary(_ request: URLRequest) throws -> Bool {
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return (json["messages"] as? [[String: String]])?.first?["role"] == "system"
    }

    nonisolated private static func response(_ request: URLRequest, summary: Bool, status: Int = 200) throws -> (Data, URLResponse) {
        let content = summary
            ? #"{"summary":"测试摘要","actionItems":[],"replySuggestions":[]}"#
            : #"{"translations":[{"index":0,"text":"测试译文"}]}"#
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
        return (data, try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: nil)))
    }

    private func withSettings(_ body: (AppSettings) async throws -> Void) async throws {
        let settings = AppSettings()
        let saved = (settings.provider, settings.apiEndpoint, settings.apiKey, settings.modelName, settings.targetLanguage)
        let performance = (settings.maxConcurrentRequests, settings.streamingMode, settings.prioritizeFirstScreen,
                           settings.useParagraphCache, settings.prefetchNearbyMail)
        defer {
            settings.provider = saved.0; settings.apiEndpoint = saved.1; settings.apiKey = saved.2
            settings.modelName = saved.3; settings.targetLanguage = saved.4
            settings.maxConcurrentRequests = performance.0; settings.streamingMode = performance.1
            settings.prioritizeFirstScreen = performance.2; settings.useParagraphCache = performance.3
            settings.prefetchNearbyMail = performance.4
        }
        settings.maxConcurrentRequests = 2
        settings.streamingMode = .disabled
        settings.prioritizeFirstScreen = true
        settings.useParagraphCache = false
        settings.prefetchNearbyMail = false
        settings.provider = .custom
        settings.apiEndpoint = "https://translator.invalid/v1"
        settings.apiKey = "test-key"
        settings.modelName = "test-model-" + UUID().uuidString
        settings.targetLanguage = .zhHans
        try await body(settings)
    }

    /// 等待明确的界面状态，短轮询仅用于有界等待，不据此推断并发/取消时序。
    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "未在期限内进入预期界面状态", file: file, line: line)
    }

    private func deleteCache(id: String, settings: AppSettings) {
        let key = MailCacheService.makeCacheKey(mailId: id, content: "Please review the budget.", targetLang: .zhHans,
                                               fingerprint: TranslationFingerprint(config: settings.toConfig()))
        MailCacheService.shared.delete(key: key)
    }

    func testSummaryIsLazyDeduplicatedAndDoesNotChangeBodySuccess() async throws {
        try await withSettings { settings in
            let log = Log(), gate = Gate()
            let id = UUID().uuidString
            let started = expectation(description: "summary started")
            let service = TranslationService(dataTask: { request in
                let summary = try Self.isSummary(request)
                if summary {
                    log.addSummary(); started.fulfill()
                    await gate.wait()
                }
                return try Self.response(request, summary: summary)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                (id, "Test", "test@example.invalid", "", "Please review the budget.")
            })
            defer { deleteCache(id: id, settings: settings); Task { await gate.open() } }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            XCTAssertEqual(log.count, 0)
            XCTAssertNil(model.email?.summary)
            model.displayMode = .summaryAndReply
            model.requestSummaryIfNeeded(settings: settings)
            await fulfillment(of: [started], timeout: 2)
            model.requestSummaryIfNeeded(settings: settings)
            XCTAssertEqual(log.count, 1)
            XCTAssertEqual(model.status, .success)
            XCTAssertEqual(model.email?.isSummaryLoading, true)
            await gate.open()
            try await waitFor { model.email?.summary == "测试摘要" }
            XCTAssertEqual(model.status, .success)
            XCTAssertEqual(model.email?.isSummaryLoading, false)
            model.requestSummaryIfNeeded(settings: settings)
            XCTAssertEqual(log.count, 1, "已有摘要无需重复请求")
        }
    }

    func testSwitchingMailCancelsOldSummaryAndCannotOverwriteNewMail() async throws {
        try await withSettings { settings in
            let gate = Gate(), started = expectation(description: "old summary started")
            let firstId = UUID().uuidString, secondId = UUID().uuidString
            var selectedId = firstId
            let service = TranslationService(dataTask: { request in
                let summary = try Self.isSummary(request)
                if summary {
                    started.fulfill()
                    // 故意模拟不响应取消的供应商返回，服务仍必须丢弃这份旧响应。
                    await gate.wait()
                }
                return try Self.response(request, summary: summary)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                (selectedId, "Test", "test@example.invalid", "", "Please review the budget.")
            })
            defer {
                deleteCache(id: firstId, settings: settings); deleteCache(id: secondId, settings: settings)
                Task { await gate.open() }
            }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            model.displayMode = .summaryAndReply
            model.requestSummaryIfNeeded(settings: settings)
            await fulfillment(of: [started], timeout: 2)
            model.displayMode = .bilingual
            selectedId = secondId
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success && model.email?.id == secondId }
            await gate.open()
            // 旧任务会在响应后检查取消；当前邮件既不接收旧摘要，也不遗留 loading。
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(model.email?.id, secondId)
            XCTAssertNil(model.email?.summary)
            XCTAssertEqual(model.email?.isSummaryLoading, false)
            XCTAssertNil(model.summaryError)
        }
    }

    func testSummaryFailureOffersRetryWithoutChangingBodyStatus() async throws {
        try await withSettings { settings in
            let log = Log(), id = UUID().uuidString
            let service = TranslationService(dataTask: { request in
                let summary = try Self.isSummary(request)
                if summary { log.addSummary() }
                return try Self.response(request, summary: summary, status: summary ? 429 : 200)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                (id, "Test", "test@example.invalid", "", "Please review the budget.")
            })
            defer { deleteCache(id: id, settings: settings) }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            model.displayMode = .summaryAndReply
            model.requestSummaryIfNeeded(settings: settings)
            try await waitFor { model.summaryError != nil }
            XCTAssertEqual(model.status, .success)
            XCTAssertEqual(model.email?.isSummaryLoading, false)
            model.requestSummaryIfNeeded(settings: settings)
            XCTAssertEqual(log.count, 1, "失败不会自动无限重试")
            model.requestSummaryIfNeeded(settings: settings, force: true)
            try await waitFor { log.count == 2 && model.summaryError != nil }
            XCTAssertEqual(model.status, .success)
        }
    }

    func testShortcutSynchronizationKeepsCompletedResultAndSummary() async throws {
        try await withSettings { settings in
            let id = UUID().uuidString, requests = Stage2Log(), reads = Stage2Log()
            let service = TranslationService(dataTask: { request in
                requests.add("request"); return try Self.response(request, summary: false)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                reads.add("read"); return (id, "Test", "", "", "Please review the budget.")
            })
            defer { deleteCache(id: id, settings: settings) }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            model.email?.summary = "preserved"
            let paragraphIDs = model.email?.paragraphs.map(\.id)
            model.synchronizeCurrentMail(settings: settings)
            model.synchronizeCurrentMail(settings: settings)
            try await waitFor { reads.all.count == 3 }
            XCTAssertEqual(requests.all.count, 1)
            XCTAssertEqual(model.email?.summary, "preserved")
            XCTAssertEqual(model.email?.paragraphs.map(\.id), paragraphIDs)
            XCTAssertEqual(model.status, .success)
        }
    }

    func testShortcutSynchronizationDoesNotCancelIdenticalInFlightTranslation() async throws {
        try await withSettings { settings in
            let id = UUID().uuidString, requests = Stage2Log(), reads = Stage2Log(), cancelled = Stage2Log()
            let gate = Gate(), started = expectation(description: "body started")
            let service = TranslationService(dataTask: { request in
                try await withTaskCancellationHandler {
                    requests.add("request")
                    if requests.all.count == 1 { started.fulfill() }
                    await gate.wait()
                    return try Self.response(request, summary: false)
                } onCancel: { cancelled.add("cancelled") }
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                reads.add("read"); return (id, "Test", "", "", "Please review the budget.")
            })
            defer { deleteCache(id: id, settings: settings); Task { await gate.open() } }
            model.triggerTranslation(settings: settings)
            await fulfillment(of: [started], timeout: 2)
            model.synchronizeCurrentMail(settings: settings)
            try await waitFor { reads.all.count == 2 }
            XCTAssertTrue(cancelled.all.isEmpty)
            XCTAssertEqual(requests.all.count, 1)
            await gate.open()
            try await waitFor { model.status == .success }
        }
    }

    func testShortcutSynchronizationUpdatesChangedSelection() async throws {
        try await withSettings { settings in
            let first = UUID().uuidString, second = UUID().uuidString, requests = Stage2Log()
            var selected = first
            let service = TranslationService(dataTask: { request in
                requests.add("request"); return try Self.response(request, summary: false)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                (selected, "Test", "", "", "Please review the budget.")
            })
            defer { deleteCache(id: first, settings: settings); deleteCache(id: second, settings: settings) }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            selected = second
            model.synchronizeCurrentMail(settings: settings)
            try await waitFor { model.status == .success && model.email?.id == second }
            XCTAssertEqual(requests.all.count, 2)
        }
    }

    func testShortcutSynchronizationClearsStaleMailWhenSelectionDisappears() async throws {
        try await withSettings { settings in
            let id = UUID().uuidString
            var hasSelection = true
            let service = TranslationService(dataTask: { try Self.response($0, summary: false) })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                if !hasSelection { throw MailScriptError.noSelection }
                return (id, "Test", "", "", "Please review the budget.")
            })
            defer { deleteCache(id: id, settings: settings) }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            hasSelection = false
            model.synchronizeCurrentMail(settings: settings)
            try await waitFor { model.status == .waitingForSelection }
            XCTAssertNil(model.email)
        }
    }

    func testLazySummaryDoesNotSendToProviderChangedAfterBodyCompletes() async throws {
        try await withSettings { settings in
            let log = Log(), id = UUID().uuidString
            let service = TranslationService(dataTask: { request in
                let summary = try Self.isSummary(request)
                if summary { log.addSummary() }
                return try Self.response(request, summary: summary)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                (id, "Test", "", "", "Please review the budget.")
            })
            let originalConfig = settings.toConfig()
            defer {
                let key = MailCacheService.makeCacheKey(mailId: id, content: "Please review the budget.", targetLang: .zhHans,
                                                       fingerprint: TranslationFingerprint(config: originalConfig))
                MailCacheService.shared.delete(key: key)
            }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            settings.provider = .mock
            model.displayMode = .summaryAndReply
            model.requestSummaryIfNeeded(settings: settings)
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(log.count, 0, "switching to an offline provider must not reuse the old online configuration")
            XCTAssertNotNil(model.summaryError)
        }
    }

    func testLazySummaryUsesRotatedCredentialsRatherThanBodySnapshot() async throws {
        try await withSettings { settings in
            let id = UUID().uuidString, log = Log()
            let service = TranslationService(dataTask: { request in
                let summary = try Self.isSummary(request)
                if summary {
                    log.addSummary()
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer rotated-offline-test-key")
                }
                return try Self.response(request, summary: summary)
            })
            let model = HUDViewModel(translationService: service, mailFetcher: {
                (id, "Test", "", "", "Please review the budget.")
            })
            defer { deleteCache(id: id, settings: settings) }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            settings.apiKey = "rotated-offline-test-key"
            model.translationSettingsDidChange(settings: settings)
            model.displayMode = .summaryAndReply
            model.requestSummaryIfNeeded(settings: settings)
            try await waitFor { model.email?.summary == "测试摘要" }
            XCTAssertEqual(log.count, 1)
        }
    }

    func testFailedOnlyRetryPreservesSuccessfulParagraphs() async throws {
        try await checkFailedRetry(changeLanguage: false)
    }

    func testFailedOnlyRetryAfterTargetLanguageChangeRetranslatesAllParagraphs() async throws {
        try await checkFailedRetry(changeLanguage: true)
    }

    private func checkFailedRetry(changeLanguage: Bool) async throws {
        try await withSettings { settings in
            let log = Stage2Log(), phase = Stage2Log(), id = UUID().uuidString
            let content = (0..<8).map { "Paragraph \($0)." }.joined(separator: "\n\n")
            let fingerprint = TranslationFingerprint(config: settings.toConfig())
            let service = TranslationService(dataTask: { request in
                let first = try XCTUnwrap(Stage2Fixtures.paragraphs(request).first)
                log.add(first)
                if phase.all.isEmpty && first == "Paragraph 2." {
                    return (Data(), Stage2Fixtures.http(request, status: 401))
                }
                return try Stage2Fixtures.batchResponse(request)
            }, runtime: ProviderRuntime())
            let model = HUDViewModel(translationService: service, mailFetcher: { (id, "Test", "", "", content) })
            defer {
                for language in [TargetLanguage.zhHans, .ja] {
                    let key = MailCacheService.makeCacheKey(mailId: id, content: content,
                                                           targetLang: language, fingerprint: fingerprint)
                    MailCacheService.shared.delete(key: key)
                }
            }
            model.triggerTranslation(settings: settings)
            try await waitFor { model.status == .success }
            XCTAssertTrue(model.isDegradedResult)
            XCTAssertEqual(log.all.count, 2)
            XCTAssertEqual(model.email?.paragraphs.filter { $0.translationError != nil }.count, 6)
            let successful = model.email?.paragraphs.prefix(2).map(\.translated)
            model.synchronizeCurrentMail(settings: settings)
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(log.all.count, 2, "重新打开同一封邮件不能重翻部分失败结果")
            XCTAssertEqual(model.email?.paragraphs.prefix(2).map(\.translated), successful)
            if changeLanguage { settings.targetLanguage = .ja }
            phase.add("retry")
            model.retranslateCurrentMail(settings: settings, onlyFailed: true)
            if changeLanguage {
                XCTAssertTrue(model.email?.paragraphs.allSatisfy { $0.translated == nil && $0.isLoading } == true)
            } else {
                XCTAssertEqual(model.email?.paragraphs.prefix(2).map(\.translated), successful)
            }
            try await waitFor { model.status == .success }
            XCTAssertFalse(model.isDegradedResult)
            XCTAssertEqual(model.email?.isTranslationComplete, true)
            XCTAssertEqual(log.all.count, changeLanguage ? 4 : 3)
            XCTAssertEqual(Array(log.all.dropFirst(2)).sorted(), changeLanguage ? ["Paragraph 0.", "Paragraph 2."] : ["Paragraph 2."])
        }
    }
}
