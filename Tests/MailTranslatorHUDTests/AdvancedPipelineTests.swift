import Foundation
import XCTest
@testable import MailTranslatorHUD

final class AdvancedPipelineTests: XCTestCase {
    func testFirstScreenAndCharacterBudgetProduceStableIndices() {
        let paragraphs = (0..<14).map { "P\($0)" }
        let batches = ProgressiveTranslationPipeline.plan(indices: Array(paragraphs.indices), paragraphs: paragraphs, prioritizeFirstScreen: true)
        XCTAssertEqual(batches.map(\.indices), [Array(0..<2), Array(2..<8), Array(8..<14)])
        let long = [String(repeating: "x", count: 7000), String(repeating: "y", count: 3000)] + Array(repeating: "z", count: 7)
        let limited = ProgressiveTranslationPipeline.plan(indices: Array(long.indices), paragraphs: long, prioritizeFirstScreen: true)
        XCTAssertEqual(limited.flatMap(\.indices), Array(long.indices))
        XCTAssertTrue(limited.allSatisfy { $0.indices.count <= 6 && ($0.indices.count == 1 || $0.indices.reduce(0) { $0 + long[$1].count } <= 6000) })
    }
    func testPartialFailurePreservesSuccessfulBatchWithoutRetranslation() async throws {
        let config = Stage2Fixtures.config(firstScreen: false), log = Stage2Log()
        let client = LLMClient(config: config, dataTask: { request in
            let paragraphs = try Stage2Fixtures.paragraphs(request)
            log.add(paragraphs.first!)
            if paragraphs.first == "P6" { return (Data(), Stage2Fixtures.http(request, status: 401)) }
            return try Stage2Fixtures.batchResponse(request)
        }, runtime: ProviderRuntime())
        let result = try await ProgressiveTranslationPipeline.translate(paragraphs: (0..<12).map { "P\($0)" }, targetLang: .zhHans, config: config, client: client)
        XCTAssertEqual(result.texts.prefix(6).compactMap { $0 }, (0..<6).map { "T-P\($0)" })
        XCTAssertEqual(result.failedIndices, Array(6..<12))
        XCTAssertEqual(log.all.sorted(), ["P0", "P6"], "鉴权失败不重试，成功批次也不重发")
    }
    func testOnlyFailedParagraphsAreRequestedOnExplicitRetry() async throws {
        let paragraphs = (0..<12).map { "P\($0)" }, config = Stage2Fixtures.config(), log = Stage2Log()
        let existing: [String?] = (0..<12).map { $0 < 6 ? "old-P\($0)" : nil }
        let client = LLMClient(config: config, dataTask: { request in
            for paragraph in try Stage2Fixtures.paragraphs(request) { log.add(paragraph) }
            return try Stage2Fixtures.batchResponse(request)
        }, runtime: ProviderRuntime())
        let result = try await ProgressiveTranslationPipeline.translate(paragraphs: paragraphs, targetLang: .zhHans, config: config, client: client, force: true, existing: existing)
        XCTAssertEqual(log.all, Array(paragraphs[6...]))
        XCTAssertEqual(result.texts.prefix(6).compactMap { $0 }, (0..<6).map { "old-P\($0)" })
        XCTAssertTrue(result.failedIndices.isEmpty)
    }
    func testTransientRateLimitRetriesOnceAndReducesProviderWindow() async throws {
        let config = Stage2Fixtures.config(concurrency: 4), log = Stage2Log(), runtime = ProviderRuntime()
        let client = LLMClient(config: config, dataTask: { request in
            log.add("request")
            if log.all.count == 1 { return (Data(), Stage2Fixtures.http(request, status: 429, headers: ["Retry-After": "0"])) }
            return try Stage2Fixtures.batchResponse(request)
        }, runtime: runtime)
        let result = try await ProgressiveTranslationPipeline.translate(paragraphs: ["P0"], targetLang: .zhHans, config: config, client: client)
        XCTAssertEqual(result.texts, ["T-P0"])
        XCTAssertEqual(log.all.count, 2)
        let limit = await runtime.concurrencyLimit(for: client.providerKey, configured: 4)
        XCTAssertEqual(limit, 1)
    }
    func testMalformedBatchSplitsOnceRatherThanFailingWholeMessage() async throws {
        let config = Stage2Fixtures.config(), log = Stage2Log()
        let client = LLMClient(config: config, dataTask: { request in
            let count = try Stage2Fixtures.paragraphs(request).count
            log.add(String(count))
            if count == 4 { return (try Stage2Fixtures.envelope("not JSON"), Stage2Fixtures.http(request)) }
            return try Stage2Fixtures.batchResponse(request)
        }, runtime: ProviderRuntime())
        let result = try await ProgressiveTranslationPipeline.translate(paragraphs: (0..<4).map { "P\($0)" }, targetLang: .zhHans, config: config, client: client)
        XCTAssertEqual(result.texts, (0..<4).map { "T-P\($0)" })
        XCTAssertEqual(log.all, ["4", "2", "2"])
    }
    func testParagraphCacheReuseAndForceRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ParagraphTranslationCache(directory: directory)
        defer { cache.clear(); try? FileManager.default.removeItem(at: directory) }
        let config = Stage2Fixtures.config(cache: true), log = Stage2Log()
        let client = LLMClient(config: config, dataTask: { request in log.add("request"); return try Stage2Fixtures.batchResponse(request) }, runtime: ProviderRuntime())
        let first = try await ProgressiveTranslationPipeline.translate(paragraphs: ["P0"], targetLang: .zhHans, config: config, client: client, cache: cache)
        let second = try await ProgressiveTranslationPipeline.translate(paragraphs: ["P0"], targetLang: .zhHans, config: config, client: client, cache: cache)
        XCTAssertEqual(first.texts, second.texts); XCTAssertEqual(second.cacheHits, 1); XCTAssertEqual(log.all.count, 1)
        _ = try await ProgressiveTranslationPipeline.translate(paragraphs: ["P0"], targetLang: .zhHans, config: config, client: client, cache: cache, force: true)
        XCTAssertEqual(log.all.count, 2)
    }
    func testUnvalidatedSSEPreviewIsNeverCached() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ParagraphTranslationCache(directory: directory)
        defer { cache.clear(); try? FileManager.default.removeItem(at: directory) }
        let config = Stage2Fixtures.config(mode: .required, cache: true), previews = Stage2Log()
        let client = LLMClient(config: config, dataTask: { _ in throw LLMError.emptyContent }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request))
            _ = try await line(Stage2Fixtures.event(#"{"translations":[{"index":0,"text":"partial"#))
            _ = try await line("")
            // EOF，没有 stop/DONE，不能把已经出现的文字当成成功译文。
        }, runtime: ProviderRuntime())
        let result = try await ProgressiveTranslationPipeline.translate(paragraphs: ["P0"], targetLang: .zhHans, config: config, client: client, cache: cache, onPreview: { _, text in previews.add(text) })
        XCTAssertFalse(previews.all.isEmpty)
        XCTAssertEqual(result.failedIndices, [0]); XCTAssertNil(result.texts[0])
        let key = ParagraphTranslationCache.makeKey(original: "P0", context: ProgressiveTranslationPipeline.context(for: 0, paragraphs: ["P0"]), targetLang: .zhHans, config: config)
        XCTAssertNil(cache.get(key: key)); XCTAssertEqual(cache.diskUsage().count, 0)
    }
    func testServiceMarksFailedParagraphsAndDoesNotCachePartialMessage() async throws {
        let config = Stage2Fixtures.config(firstScreen: false), outcomes = Stage2Log()
        let service = TranslationService(dataTask: { request in
            if try Stage2Fixtures.paragraphs(request).first == "P6" { return (Data(), Stage2Fixtures.http(request, status: 401)) }
            return try Stage2Fixtures.batchResponse(request)
        }, runtime: ProviderRuntime())
        let message = EmailMessage(id: UUID().uuidString, subject: "Test", sender: "", date: "", rawContent: "test",
                                   paragraphs: (0..<12).map { EmailParagraph(original: "P\($0)") })
        let result = try await service.translateEmailSegmentStreaming(message: message, targetLang: .zhHans, config: config, force: true,
            onParagraphChunk: { _, _ in }, onParagraphComplete: { _, _ in }, onProgressUpdate: { _, _ in }, onSummaryUpdate: { _, _, _ in },
            onOutcome: { if case .partiallyTranslated(let count, _) = $0 { outcomes.add(String(count)) } })
        XCTAssertEqual(outcomes.all, ["6"])
        XCTAssertEqual(result.paragraphs.prefix(6).map(\.translated), (0..<6).map { "T-P\($0)" })
        XCTAssertTrue(result.paragraphs.suffix(6).allSatisfy { $0.translationError != nil && !$0.isLoading })
        XCTAssertFalse(result.isTranslationComplete)
        let key = MailCacheService.makeCacheKey(mailId: message.id, content: message.rawContent, targetLang: .zhHans, fingerprint: TranslationFingerprint(config: config))
        XCTAssertNil(MailCacheService.shared.get(key: key))
    }
    func testCustomEndpointAndFallbackProfileAffectFingerprint() {
        let first = Stage2Fixtures.config(model: "same-model")
        let other = TranslationConfig(provider: .custom, apiEndpoint: "https://other.invalid/v1", apiKey: "test-key", modelName: "same-model")
        XCTAssertNotEqual(TranslationFingerprint(config: first), TranslationFingerprint(config: other))
        let normalized = TranslationConfig(provider: .custom, apiEndpoint: "https://translator.invalid/v1///", apiKey: "different-test-key", modelName: "same-model")
        XCTAssertEqual(TranslationFingerprint(config: first), TranslationFingerprint(config: normalized))
    }
}
