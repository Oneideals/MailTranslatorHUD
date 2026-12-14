import Foundation
import XCTest
@testable import MailTranslatorHUD

final class CompatibilityRegressionTests: XCTestCase {
    func testBasicChatLearnsJSONRejectionWithOnlyOneFallback() async throws {
        for status in [400, 422] {
            let log = Stage2Log(), runtime = ProviderRuntime()
            let client = LLMClient(config: Stage2Fixtures.config(), dataTask: { request in
                let body = try Stage2Fixtures.body(request)
                XCTAssertNil(body["stream"], "普通请求不得发送不兼容的 stream:false")
                let enabled = body["response_format"] != nil
                log.add(enabled ? "on" : "off")
                if enabled { return (Data(), Stage2Fixtures.http(request, status: status)) }
                return (try Stage2Fixtures.envelope("summary"), Stage2Fixtures.http(request))
            }, runtime: runtime)
            let first = try await client.chat(messages: [], responseFormatJSON: true, timeout: 45)
            let second = try await client.chat(messages: [], responseFormatJSON: true, timeout: 45)
            XCTAssertEqual(first, "summary")
            XCTAssertEqual(second, "summary")
            XCTAssertEqual(log.all, ["on", "off", "off"])
        }
    }

    func testBasicChatRespectsBodyRateLimitCooldownWithoutSendingRequest() async throws {
        let runtime = ProviderRuntime(), requests = Stage2Log()
        let client = LLMClient(config: Stage2Fixtures.config(), dataTask: { request in
            requests.add("request")
            return (try Stage2Fixtures.envelope("summary"), Stage2Fixtures.http(request))
        }, runtime: runtime)
        await runtime.recordRateLimit(for: client.providerKey, retryAfter: "120")
        do {
            _ = try await client.chat(messages: [], responseFormatJSON: false, timeout: 45)
            XCTFail("summary must obey the body request's cooldown")
        } catch { XCTAssertEqual(error as? LLMError, .badStatus(429)) }
        XCTAssertTrue(requests.all.isEmpty)
    }

    func testBasicChatRecords429ForSubsequentBodyRequests() async throws {
        let runtime = ProviderRuntime(), requests = Stage2Log()
        let client = LLMClient(config: Stage2Fixtures.config(), dataTask: { request in
            requests.add("request")
            return (Data(), Stage2Fixtures.http(request, status: 429, headers: ["Retry-After": "120"]))
        }, runtime: runtime)
        do { _ = try await client.chat(messages: [], responseFormatJSON: false, timeout: 45); XCTFail("must fail") }
        catch { XCTAssertEqual(error as? LLMError, .badStatus(429)) }
        do { _ = try await client.chatForTranslation(messages: [], mode: .disabled); XCTFail("must obey cooldown") }
        catch { XCTAssertEqual(error as? LLMError, .badStatus(429)) }
        XCTAssertEqual(requests.all, ["request"])
    }

    func testAGyParagraphAlignmentRejectsOriginalTextFallbackAndMissingTags() throws {
        XCTAssertEqual(try TranslationService.alignedAGyTexts("[P2] Two [P1] One", expectedCount: 2), ["One", "Two"])
        for raw in ["untagged text", "[P1] One", "[P1] One [P1] Again", "[P0] Invalid [P2] Two", "[P1]   [P2] Two"] {
            XCTAssertThrowsError(try TranslationService.alignedAGyTexts(raw, expectedCount: 2))
        }
    }

    func testReplyScriptChecksMailIdentityBeforeCreatingDraft() throws {
        let script = try XCTUnwrap(MailScriptService.replyScript(replyBody: "A \\\"quoted\\\" draft", expectedMailId: "123"))
        let check = try XCTUnwrap(script.range(of: "ERROR:SELECTION_CHANGED"))
        let reply = try XCTUnwrap(script.range(of: "set replyMsg to reply"))
        XCTAssertLessThan(check.lowerBound, reply.lowerBound)
        XCTAssertTrue(script.contains("((id of theMsg) as string) is not \"123\""))
        XCTAssertNil(MailScriptService.replyScript(replyBody: "draft", expectedMailId: "not-an-id"))
    }

    func testBasicChatDoesNotHideAuthenticationOrRateLimitErrors() async throws {
        for status in [401, 429] {
            let log = Stage2Log(), runtime = ProviderRuntime()
            let client = LLMClient(config: Stage2Fixtures.config(), dataTask: { request in
                log.add("request")
                return (Data(), Stage2Fixtures.http(request, status: status))
            }, runtime: runtime)
            do {
                _ = try await client.chat(messages: [], responseFormatJSON: true, timeout: 45)
                XCTFail("必须向调用方报告错误")
            } catch { XCTAssertEqual(error as? LLMError, .badStatus(status)) }
            XCTAssertEqual(log.all.count, 1)
            let capabilities = await runtime.capabilities(for: client.providerKey)
            XCTAssertNil(capabilities.jsonMode)
        }
    }

    func testBasicChatChecksCancellationBeforeAndAfterTransport() async throws {
        let log = Stage2Log()
        let client = LLMClient(config: Stage2Fixtures.config(), dataTask: { request in
            log.add("request")
            withUnsafeCurrentTask { $0?.cancel() }
            return (try Stage2Fixtures.envelope("stale"), Stage2Fixtures.http(request))
        }, runtime: ProviderRuntime())
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.chat(messages: [], responseFormatJSON: false, timeout: 45)
        }
        do { _ = try await preCancelled.value; XCTFail("不能忽略预取消") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(log.all.isEmpty)
        let cancelledAfterResponse = Task {
            try await client.chat(messages: [], responseFormatJSON: false, timeout: 45)
        }
        do { _ = try await cancelledAfterResponse.value; XCTFail("不能返回已取消的旧响应") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(log.all.count, 1)
    }

    func testNonStreamingPathsRejectOversizedResponsesBeforeDecoding() async throws {
        let client = LLMClient(config: Stage2Fixtures.config(), dataTask: { request in
            XCTAssertNil(try Stage2Fixtures.body(request)["stream"])
            return (Data(repeating: 32, count: 2_000_001), Stage2Fixtures.http(request))
        }, runtime: ProviderRuntime())
        do { _ = try await client.chat(messages: [], responseFormatJSON: false, timeout: 45); XCTFail("应限制响应大小") }
        catch { XCTAssertEqual(error as? LLMError, .responseTooLarge) }
        do { _ = try await client.chatForTranslation(messages: [], mode: .disabled); XCTFail("应限制响应大小") }
        catch { XCTAssertEqual(error as? LLMError, .responseTooLarge) }
    }

    func testMalformedSSEEventHasTypedErrorAndBoundedAutomaticFallback() async throws {
        var decoder = SSEChatDecoder()
        _ = try decoder.line("data: {broken")
        XCTAssertThrowsError(try decoder.line("")) { XCTAssertEqual($0 as? LLMError, .invalidStream) }
        let log = Stage2Log(), runtime = ProviderRuntime()
        let client = LLMClient(config: Stage2Fixtures.config(mode: .automatic), dataTask: { request in
            log.add("data")
            XCTAssertNil(try Stage2Fixtures.body(request)["stream"])
            return (try Stage2Fixtures.envelope("ok"), Stage2Fixtures.http(request))
        }, streamTask: { request, response, line in
            log.add("stream")
            try await response(Stage2Fixtures.http(request, headers: ["Content-Type": "text/event-stream"]))
            _ = try await line("data: {broken")
            _ = try await line("")
        }, runtime: runtime)
        let first = try await client.chatForTranslation(messages: [], mode: .automatic)
        let second = try await client.chatForTranslation(messages: [], mode: .automatic)
        XCTAssertEqual(first, "ok"); XCTAssertEqual(second, "ok")
        XCTAssertEqual(log.all, ["stream", "data", "data"])
    }

    func testJSONModeRejectionDoesNotDisableSupportedStreaming() async throws {
        let log = Stage2Log(), runtime = ProviderRuntime()
        let client = LLMClient(config: Stage2Fixtures.config(mode: .automatic), dataTask: { _ in
            XCTFail("支持 SSE 时不应降为普通请求"); throw LLMError.emptyContent
        }, streamTask: { request, response, line in
            let enabled = try Stage2Fixtures.body(request)["response_format"] != nil
            log.add(enabled ? "on" : "off")
            try await response(Stage2Fixtures.http(request, status: enabled ? 422 : 200))
            if !enabled {
                _ = try await line(Stage2Fixtures.event("ok")); _ = try await line("")
                _ = try await line("data: [DONE]"); _ = try await line("")
            }
        }, runtime: runtime)
        let first = try await client.chatForTranslation(messages: [], mode: .automatic)
        let second = try await client.chatForTranslation(messages: [], mode: .automatic)
        XCTAssertEqual(first, "ok"); XCTAssertEqual(second, "ok")
        XCTAssertEqual(log.all, ["on", "off", "off"])
        let capabilities = await runtime.capabilities(for: client.providerKey)
        XCTAssertEqual(capabilities.streaming, true)
        XCTAssertEqual(capabilities.jsonMode, false)
    }

    func testSSEBoundsMultilineEventSize() throws {
        var decoder = SSEChatDecoder()
        let field = "data: " + String(repeating: "x", count: 1_000_000)
        _ = try decoder.line(field)
        XCTAssertThrowsError(try decoder.line(field)) { XCTAssertEqual($0 as? LLMError, .responseTooLarge) }
    }

    func testRequiredStreamingDoesNotFallbackAfterMalformedEvent() async throws {
        let client = LLMClient(config: Stage2Fixtures.config(mode: .required), dataTask: { _ in
            XCTFail("强制流式不能发普通请求"); throw LLMError.emptyContent
        }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request))
            _ = try await line("data: {broken"); _ = try await line("")
        }, runtime: ProviderRuntime())
        do { _ = try await client.chatForTranslation(messages: [], mode: .required); XCTFail("应报告流式错误") }
        catch { XCTAssertEqual(error as? LLMError, .invalidStream) }
    }

    func testNativeLineSequencePreservesSSEBlankEventBoundaries() async throws {
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in "data: first\r\n\r\ndata: second\n\n".utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        let lines = Stage2Log()
        try await StreamingLineReader.consume(bytes) { lines.add($0); return true }
        XCTAssertEqual(lines.all, ["data: first", "", "data: second", ""], "原生传输必须保留 SSE 空行边界")
    }

    func testByteFramingHandlesCRUnicodeBOMAndFinalLine() async throws {
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in "\u{feff}data: 你好\r\rdata: 🚀\r\n\r\ntail".utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        let lines = Stage2Log()
        try await StreamingLineReader.consume(bytes) { lines.add($0); return true }
        XCTAssertEqual(lines.all, ["data: 你好", "", "data: 🚀", "", "tail"])
    }

    func testByteFramingStopsAfterConsumerDeclines() async throws {
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in "first\n\nsecond\n\n".utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        let lines = Stage2Log()
        try await StreamingLineReader.consume(bytes) { lines.add($0); return false }
        XCTAssertEqual(lines.all, ["first"])
    }

    func testByteFramingChecksCancellationBetweenCallbacks() async throws {
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in "first\n\nsecond\n\n".utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        let lines = Stage2Log()
        let task = Task {
            try await StreamingLineReader.consume(bytes) {
                lines.add($0)
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        do { try await task.value; XCTFail("必须停止已取消的流") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(lines.all, ["first"])
    }

    func testByteFramingRejectsInvalidUTF8() async throws {
        let bytes = AsyncStream<UInt8> { continuation in
            continuation.yield(255); continuation.yield(10); continuation.finish()
        }
        do {
            try await StreamingLineReader.consume(bytes) { _ in XCTFail("不得发布乱码"); return true }
            XCTFail("应报告无效 UTF-8")
        } catch { XCTAssertEqual(error as? LLMError, .invalidStream) }
    }

    func testByteFramingFeedsCompleteSSEEventsToClient() async throws {
        let log = Stage2Log()
        let client = LLMClient(config: Stage2Fixtures.config(mode: .required), dataTask: { _ in
            XCTFail("不应走非流式请求"); throw LLMError.emptyContent
        }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request, headers: ["Content-Type": "text/event-stream"]))
            let payload = try Stage2Fixtures.event("你好") + "\r\n\r\n: heartbeat\r\n\r\n"
                + Stage2Fixtures.event("世界") + "\n\ndata: [DONE]\n\n"
            let bytes = AsyncStream<UInt8> { continuation in
                for byte in payload.utf8 { continuation.yield(byte) }
                continuation.finish()
            }
            try await StreamingLineReader.consume(bytes, onLine: line)
        }, runtime: ProviderRuntime())
        let result = try await client.chatForTranslation(messages: [], mode: .required) { log.add($0) }
        XCTAssertEqual(result, "你好世界")
        XCTAssertEqual(log.all, ["你好", "世界"])
    }

    func testNetworkMetricDurationHandlesMissingAndReversedDates() {
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(TranslationNetworkMetrics.milliseconds(start, start.addingTimeInterval(1)), 1000)
        XCTAssertEqual(TranslationNetworkMetrics.milliseconds(start, start.addingTimeInterval(-1)), 0)
        XCTAssertEqual(TranslationNetworkMetrics.milliseconds(nil, start), -1)
        XCTAssertEqual(TranslationNetworkMetrics.milliseconds(start, nil), -1)
    }

    func testAppleFallbackFingerprintIncludesActualProfile() {
        func fingerprint(endpoint: String, model: String) -> TranslationFingerprint {
            let config = TranslationConfig(provider: .appleSystem, apiEndpoint: "", apiKey: "", modelName: "system",
                llmFallback: LLMFallbackProfile(provider: .custom, endpoint: endpoint, model: model))
            return TranslationService.fingerprint(for: .llm, config: config)
        }
        let base = fingerprint(endpoint: "https://translator.invalid/v1", model: "model-a")
        XCTAssertEqual(base.model, "system-on-device+llm-fallback")
        XCTAssertEqual(base.promptVersion, "v2-context")
        XCTAssertEqual(base, fingerprint(endpoint: "https://translator.invalid/v1///", model: "model-a"))
        XCTAssertNotEqual(base, fingerprint(endpoint: "https://other.invalid/v1", model: "model-a"))
        XCTAssertNotEqual(base, fingerprint(endpoint: "https://translator.invalid/v1", model: "model-b"))
    }
}
