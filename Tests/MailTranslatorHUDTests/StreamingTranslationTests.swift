import Foundation
import XCTest
@testable import MailTranslatorHUD

final class StreamingTranslationTests: XCTestCase {
    func testIncrementalJSONPreservesEscapesUnicodeAndBraces() throws {
        var parser = StreamingBatchJSON(expectedCount: 1)
        let json = #"{"translations":[{"index":0,"text":"line\n\"quoted\" { } 🚀"}]}"#
        var previews: [StreamingBatchJSON.Preview] = []
        for ch in json { previews += try parser.append(String(ch)) }
        XCTAssertEqual(previews.last?.text, "line\n\"quoted\" { } 🚀")
        XCTAssertTrue(previews.allSatisfy { !$0.text.contains("�") })
        XCTAssertGreaterThan(previews.count, 1, "必须在整段 JSON 完成前产生增量预览")
    }
    func testReorderedFieldsWaitForSafeObjectAndDuplicatesThrow() throws {
        var parser = StreamingBatchJSON(expectedCount: 1)
        XCTAssertTrue(try parser.append(#"{"translations":[{"text":"abc""#).isEmpty)
        XCTAssertEqual(try parser.append(#", "index":0}"#).last?.text, "abc")
        XCTAssertThrowsError(try parser.append(#",{"index":0,"text":"duplicate"}]}"#)) {
            XCTAssertEqual($0 as? BatchTranslationError, .duplicateIndex(0))
        }
    }
    func testOutOfRangePreviewIsRejected() {
        var parser = StreamingBatchJSON(expectedCount: 1)
        XCTAssertThrowsError(try parser.append(#"{"translations":[{"index":5,"text":"wrong""#))
    }
    func testSSEHandlesMultilineDataHeartbeatsAndCRLF() throws {
        var decoder = SSEChatDecoder()
        XCTAssertNil(try decoder.line(": heartbeat\r"))
        XCTAssertNil(try decoder.line("event: message\r"))
        XCTAssertNil(try decoder.line(#"data: {"choices":["# + "\r"))
        XCTAssertNil(try decoder.line(#"data: {"index":0,"delta":{"content":"你好"}}]}"# + "\r"))
        XCTAssertEqual(try decoder.line("\r"), "你好")
        _ = try decoder.line("data: [DONE]")
        _ = try decoder.line("")
        XCTAssertEqual(try decoder.checkedContent(), "你好")
    }
    func testSSERejectsTruncationAndLengthFinishReason() throws {
        var decoder = SSEChatDecoder()
        _ = try decoder.line(Stage2Fixtures.event("partial")); _ = try decoder.line("")
        XCTAssertThrowsError(try decoder.checkedContent()) { XCTAssertEqual($0 as? LLMError, .incompleteStream) }
        _ = try decoder.line(Stage2Fixtures.event(reason: "length"))
        XCTAssertThrowsError(try decoder.line("")) { XCTAssertEqual($0 as? LLMError, .incompleteStream) }
    }
    func testSSEAllowsStopWithoutDoneAndIgnoresOtherChoices() throws {
        var decoder = SSEChatDecoder()
        _ = try decoder.line(Stage2Fixtures.event("wrong", index: 1)); _ = try decoder.line("")
        _ = try decoder.line(Stage2Fixtures.event("correct")); _ = try decoder.line("")
        _ = try decoder.line(Stage2Fixtures.event(reason: "stop")); _ = try decoder.flush()
        XCTAssertEqual(try decoder.checkedContent(), "correct")
    }
    func testStopWithoutDoneStopsReadingAnOpenConnection() async throws {
        let client = LLMClient(config: Stage2Fixtures.config(mode: .required), dataTask: { _ in
            throw LLMError.emptyContent
        }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request, headers: ["Content-Type": "text/event-stream"]))
            _ = try await line(Stage2Fixtures.event("complete"))
            _ = try await line("")
            _ = try await line(Stage2Fixtures.event(reason: "stop"))
            let keepReading = try await line("")
            XCTAssertFalse(keepReading, "stop must terminate consumption even if the server keeps the socket open")
            if keepReading { throw LLMError.incompleteStream }
        }, runtime: ProviderRuntime())
        let result = try await client.chatForTranslation(messages: [], mode: .required)
        XCTAssertEqual(result, "complete")
    }

    func testAutomaticModeConsumesEnvelopeWithMissingContentTypeOnce() async throws {
        let requests = Stage2Log()
        let client = LLMClient(config: Stage2Fixtures.config(mode: .automatic), dataTask: { _ in
            XCTFail("must not send a duplicate paid request"); throw LLMError.emptyContent
        }, streamTask: { request, response, line in
            requests.add("request")
            try await response(Stage2Fixtures.http(request))
            _ = try await line(String(decoding: Stage2Fixtures.envelope("ok"), as: UTF8.self))
        }, runtime: ProviderRuntime())
        let result = try await client.chatForTranslation(messages: [], mode: .automatic)
        XCTAssertEqual(result, "ok")
        XCTAssertEqual(requests.all, ["request"])
    }

    func testClientDeliversDeltaBeforeStreamCompletes() async throws {
        let runtime = ProviderRuntime(), config = Stage2Fixtures.config(mode: .required)
        let gate = Stage2Gate(), previews = Stage2Log()
        let previewSeen = expectation(description: "preview before completion")
        let client = LLMClient(config: config, dataTask: { _ in XCTFail("不应走非流式"); throw LLMError.emptyContent }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request, headers: ["Content-Type": "text/event-stream"]))
            _ = try await line(Stage2Fixtures.event("first")); _ = try await line("")
            await gate.wait()
            _ = try await line(Stage2Fixtures.event(" second")); _ = try await line("")
            _ = try await line("data: [DONE]"); _ = try await line("")
        }, runtime: runtime)
        let task = Task {
            try await client.chatForTranslation(messages: [], mode: .required) { text in previews.add(text); if text == "first" { previewSeen.fulfill() } }
        }
        await fulfillment(of: [previewSeen], timeout: 2)
        XCTAssertEqual(previews.all, ["first"])
        await gate.open()
        let result = try await task.value
        XCTAssertEqual(result, "first second")
    }
    func testAutoNegotiatesStreamingAndJSONModeOncePerProvider() async throws {
        let log = Stage2Log(), runtime = ProviderRuntime(), config = Stage2Fixtures.config(mode: .automatic)
        let client = LLMClient(config: config, dataTask: { request in
            let body = try Stage2Fixtures.body(request)
            let hasFormat = body["response_format"] != nil
            log.add(hasFormat ? "json:on" : "json:off")
            if hasFormat { return (Data(), Stage2Fixtures.http(request, status: 400)) }
            return (try Stage2Fixtures.envelope("ok"), Stage2Fixtures.http(request))
        }, streamTask: { request, response, _ in
            log.add("sse")
            try await response(Stage2Fixtures.http(request, status: 400))
        }, runtime: runtime)
        let first = try await client.chatForTranslation(messages: [], mode: .automatic)
        let second = try await client.chatForTranslation(messages: [], mode: .automatic)
        XCTAssertEqual(first, "ok"); XCTAssertEqual(second, "ok")
        XCTAssertEqual(log.all, ["sse", "sse", "json:off", "json:off"])
    }
    func testAutoConsumesNonStreamingEnvelopeWithoutSecondRequest() async throws {
        let config = Stage2Fixtures.config(mode: .automatic), runtime = ProviderRuntime()
        let client = LLMClient(config: config, dataTask: { _ in XCTFail("不应重复发请求"); throw LLMError.emptyContent }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request, headers: ["Content-Type": "application/json"]))
            _ = try await line(String(decoding: Stage2Fixtures.envelope("ok"), as: UTF8.self))
        }, runtime: runtime)
        let result = try await client.chatForTranslation(messages: [], mode: .automatic)
        XCTAssertEqual(result, "ok")
        let capability = await runtime.capabilities(for: client.providerKey)
        XCTAssertEqual(capability.streaming, false)
    }
    func testRequiredModeRejectsNonStreamingEnvelope() async throws {
        let config = Stage2Fixtures.config(mode: .required)
        let client = LLMClient(config: config, dataTask: { _ in throw LLMError.emptyContent }, streamTask: { request, response, line in
            try await response(Stage2Fixtures.http(request, headers: ["Content-Type": "application/json"]))
            _ = try await line(String(decoding: Stage2Fixtures.envelope("ok"), as: UTF8.self))
        }, runtime: ProviderRuntime())
        do { _ = try await client.chatForTranslation(messages: [], mode: .required); XCTFail("强制流式不能静默回退") }
        catch { XCTAssertEqual(error as? LLMError, .streamingUnavailable) }
    }
    func testCancellationReleasesProviderPermitAndStopsStream() async throws {
        let started = expectation(description: "stream started")
        let runtime = ProviderRuntime(), config = Stage2Fixtures.config(mode: .required, concurrency: 1)
        let client = LLMClient(config: config, dataTask: { _ in throw LLMError.emptyContent }, streamTask: { request, response, _ in
            try await response(Stage2Fixtures.http(request)); started.fulfill()
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }, runtime: runtime)
        let task = Task { try await client.chatForTranslation(messages: [], mode: .required) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("必须响应取消") } catch { XCTAssertTrue(error is CancellationError) }
        // 如果许可未释放，下面 acquire 会挂住；用可取消的有界竞赛验证。
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await runtime.acquire(for: client.providerKey, configured: 1); await runtime.release(for: client.providerKey); return true }
            group.addTask { try await Task.sleep(nanoseconds: 1_000_000_000); return false }
            let acquired = try await group.next()
            group.cancelAll()
            XCTAssertEqual(acquired, true)
        }
    }
    func testRateLimitReducesConcurrencyAndDoesNotRetryBeforeLongCooldown() async throws {
        let runtime = ProviderRuntime()
        await runtime.recordRateLimit(for: "test", retryAfter: "120")
        let limit = await runtime.concurrencyLimit(for: "test", configured: 4)
        XCTAssertEqual(limit, 1)
        do { try await runtime.acquire(for: "test", configured: 4); XCTFail("长冷却应该提示限流，不提前请求") }
        catch { XCTAssertEqual(error as? LLMError, .badStatus(429)) }
    }
}
