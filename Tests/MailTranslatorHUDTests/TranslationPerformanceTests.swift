import Foundation
import XCTest
import MailTranslatorHUD

/// 服务级性能不变量：正文没有人为延迟、不发摘要请求，取消和半成品缓存互不混淆。
final class TranslationPerformanceTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ value: String) { lock.lock(); defer { lock.unlock() }; values.append(value) }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private func config(concurrency: Int = 2) -> TranslationConfig {
        TranslationConfig(provider: .custom, apiEndpoint: "https://translator.invalid/v1///",
                          apiKey: "test-key", modelName: "test-model",
                          maxConcurrentRequests: concurrency)
    }

    private func message(count: Int) -> EmailMessage {
        let paragraphs = (0..<count).map { EmailParagraph(original: "P\($0)", isLoading: true) }
        return EmailMessage(id: UUID().uuidString, subject: "Test", sender: "test@example.invalid", date: "",
                            rawContent: paragraphs.map(\.original).joined(separator: "\n\n"),
                            paragraphs: paragraphs, isSummaryLoading: true)
    }

    private static func response(_ request: URLRequest, content: String, status: Int = 200) throws -> (Data, URLResponse) {
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status,
                                                    httpVersion: "HTTP/1.1", headerFields: nil))
        return (data, response)
    }

    private static func batchResponse(_ request: URLRequest) throws -> (Data, URLResponse) {
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        let prompt = try XCTUnwrap(messages.last?["content"])
        let block = try XCTUnwrap(prompt.components(separatedBy: "【待翻译段落】").last)
        let items: [[String: Any]] = block.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: ". ")
            guard parts.count == 2, let index = Int(parts[0]) else { return nil }
            return ["index": index, "text": "T-" + parts[1]]
        }
        XCTAssertFalse(items.isEmpty, "正文阶段不应发出额外的摘要请求")
        let payload = try JSONSerialization.data(withJSONObject: ["translations": items])
        return try response(request, content: String(decoding: payload, as: UTF8.self))
    }

    func testBodyCompletesWithoutSummaryRequestsOrTypewriterDelay() async throws {
        let requests = Log(), completions = Log(), chunks = Log(), progress = Log()
        let service = TranslationService(dataTask: { request in
            requests.append(request.url?.absoluteString ?? "")
            return try Self.batchResponse(request)
        })
        let mail = message(count: 18), config = config()
        let key = MailCacheService.makeCacheKey(mailId: mail.id, content: mail.rawContent,
                                               targetLang: .zhHans, fingerprint: TranslationFingerprint(config: config))
        let startedAt = Date()
        let result = try await service.translateEmailSegmentStreaming(
            message: mail, targetLang: .zhHans, config: config, force: true,
            onParagraphChunk: { _, text in chunks.append(text) },
            onParagraphComplete: { index, _ in completions.append(String(index)) },
            onProgressUpdate: { count, _ in progress.append(String(count)) },
            onSummaryUpdate: { summary, actions, suggestions in
                XCTAssertNil(summary); XCTAssertTrue(actions.isEmpty); XCTAssertTrue(suggestions.isEmpty)
            }
        )
        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertLessThan(elapsed, 2, "无网络等待的正文不能花时间模拟逐字输出")
        XCTAssertEqual(requests.all.count, 4, "首屏优先时 18 段切成 [2, 6, 6, 4]，不额外发摘要请求")
        XCTAssertEqual(Set(completions.all), Set((0..<18).map(String.init)))
        XCTAssertEqual(progress.all, (1...18).map(String.init), "并发乱序完成时进度仍是已完成段数")
        XCTAssertTrue(chunks.all.isEmpty)
        XCTAssertEqual(result.paragraphs.map(\.translated), (0..<18).map { "T-P\($0)" })
        XCTAssertTrue(result.isTranslationComplete)
        XCTAssertFalse(result.isSummaryLoading)
        XCTAssertNotNil(MailCacheService.shared.get(key: key))
        // 等异步 L2 写入落定，再删除自己创建的测试记录。
        try await Task.sleep(nanoseconds: 150_000_000)
        MailCacheService.shared.delete(key: key)
    }

    func testCancellationDuringSuccessfulBatchCallbackSkipsCacheAndRemainingCallbacks() async throws {
        let completions = Log()
        let service = TranslationService(dataTask: { request in try Self.batchResponse(request) })
        let mail = message(count: 12), config = config()
        let key = MailCacheService.makeCacheKey(mailId: mail.id, content: mail.rawContent,
                                               targetLang: .zhHans, fingerprint: TranslationFingerprint(config: config))
        let task = Task {
            try await service.translateEmailSegmentStreaming(
                message: mail, targetLang: .zhHans, config: config, force: true,
                onParagraphChunk: { _, _ in },
                onParagraphComplete: { index, _ in
                    completions.append(String(index))
                    withUnsafeCurrentTask { $0?.cancel() }
                },
                onProgressUpdate: { _, _ in XCTFail("取消后不应更新进度") },
                onSummaryUpdate: { _, _, _ in XCTFail("取消后不应更新摘要") }
            )
        }
        do { _ = try await task.value; XCTFail("应上抛取消") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(completions.all.count, 1)
        XCTAssertNil(MailCacheService.shared.get(key: key))
    }

    func testIncompleteMessageCannotBePersistedOrHitFromLegacyDiskCache() throws {
        let mail = message(count: 2), cache = MailCacheService()
        let key = "partial-test-" + UUID().uuidString
        let file = MailCacheService.cacheDirectory.appendingPathComponent(key + ".json")
        XCTAssertFalse(mail.isTranslationComplete)
        cache.set(key: key, message: mail, targetLang: .zhHans)
        XCTAssertNil(cache.get(key: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        // 模拟旧版本已经落盘的半成品；新版本也不能把它当成翻译完成。
        let record = MailCacheService.DiskCacheRecord(mailId: mail.id, targetLanguage: TargetLanguage.zhHans.rawValue, message: mail)
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(cache.get(key: key))
    }

    func testCompleteBodyDoesNotRequireSummaryForCacheEligibility() {
        var mail = message(count: 2)
        mail.paragraphs[0].translated = "第一段"
        mail.paragraphs[0].isLoading = false
        XCTAssertFalse(mail.isTranslationComplete)
        mail.paragraphs[1].translated = "第二段"
        mail.paragraphs[1].isLoading = false
        XCTAssertTrue(mail.isTranslationComplete)
        XCTAssertTrue(mail.isSummaryLoading, "摘要和正文的完成状态相互独立")
    }

    func testSummaryReusesNormalizedClientAndPropagatesHTTPFailures() async throws {
        let requests = Log()
        let service = TranslationService(dataTask: { request in
            requests.append(request.url?.absoluteString ?? "")
            return try Self.response(request, content: "", status: 429)
        })
        do {
            _ = try await service.requestSummaryAndSuggestions(message: message(count: 1), targetLang: .zhHans, config: config())
            XCTFail("摘要错误需要让调用方显示重试入口")
        } catch { XCTAssertEqual(error as? LLMError, .badStatus(429)) }
        XCTAssertEqual(requests.all, ["https://translator.invalid/v1/chat/completions"])
    }

    func testConfigClampsConcurrencyAndFallbackPreservesIt() {
        XCTAssertEqual(config(concurrency: -1).maxConcurrentRequests, 1)
        XCTAssertEqual(config(concurrency: 8).maxConcurrentRequests, 4)
        let profile = LLMFallbackProfile(provider: .custom, endpoint: "https://translator.invalid/v1", model: "test-model")
        let original = TranslationConfig(provider: .appleSystem, apiEndpoint: "", apiKey: "test-key",
                                         modelName: "system-on-device", llmFallback: profile, maxConcurrentRequests: 3)
        XCTAssertEqual(TranslationService.requestConfig(for: .llm, from: original).maxConcurrentRequests, 3)
    }
}
