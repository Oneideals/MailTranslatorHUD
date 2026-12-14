import Foundation
import XCTest
@testable import MailTranslatorHUD

/// 钉死 AGy ACP 的协议编解码与旧模型 ID 映射，不依赖本机真的运行 `agy`。
///
/// 真正的进程 / stdio 那部分靠 `AGYACPClient` 内部实现；这里把协议层做成纯函数后逐条断言：
/// 请求行格式、initialize capabilities、响应路由、文本增量累积、错误响应解析、旧 ID 映射。
final class AGYACPClientTests: XCTestCase {

    func testBootstrapIDsNeverCollideWithBusinessRequests() {
        XCTAssertTrue(AGYACPClient.isBootstrapRequestID(1))
        XCTAssertTrue(AGYACPClient.isBootstrapRequestID(2))
        XCTAssertEqual(AGYACPClient.firstBusinessRequestID, 3)
        XCTAssertFalse(AGYACPClient.isBootstrapRequestID(AGYACPClient.firstBusinessRequestID),
                       "第一个业务请求不得落进 initialize/session-new 的响应分支")
    }

    func testReadyConnectionReusesProcessInsteadOfSpawningAnother() {
        XCTAssertTrue(AGYACPClient.shouldReuseExistingProcess(
            hasActiveJob: false, queueIsEmpty: true, isReady: true, hasSession: true))
        XCTAssertFalse(AGYACPClient.shouldReuseExistingProcess(
            hasActiveJob: true, queueIsEmpty: true, isReady: true, hasSession: true),
                       "有在途任务时必须排队，不能并发打进同一 session")
        XCTAssertFalse(AGYACPClient.shouldReuseExistingProcess(
            hasActiveJob: false, queueIsEmpty: true, isReady: false, hasSession: false),
                       "握手未完成时不能假定 session 存在")
    }

    // MARK: - 1. NDJSON 请求构造

    func testRequestLineIsSingleJSONLineWithLF() throws {
        let line = AGYACPClient.requestLine(
            id: 4,
            method: "session/prompt",
            params: ["sessionId": "s-1", "prompt": [["type": "text", "text": "hello"]]]
        )
        XCTAssertTrue(line.hasSuffix("\n"), "每行必须以 LF 结尾")
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1, "一次请求只能是一行")

        let json = try XCTUnwrap(line.trimmingCharacters(in: .newlines).data(using: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(object["id"] as? Int, 4)
        XCTAssertEqual(object["method"] as? String, "session/prompt")
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "s-1")
        let prompt = try XCTUnwrap(params["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.first?["type"] as? String, "text")
        XCTAssertEqual(prompt.first?["text"] as? String, "hello")
    }

    func testInitializeLineCarriesProtocolVersionAndFilesystemCapabilities() throws {
        let line = AGYACPClient.initializeLine(id: 1)
        let object = try Self.jsonObject(from: line)
        XCTAssertEqual(object["method"] as? String, "initialize")
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertEqual(params["protocolVersion"] as? Int, 1)
        let caps = try XCTUnwrap(params["clientCapabilities"] as? [String: Any])
        let fs = try XCTUnwrap(caps["fs"] as? [String: Any])
        XCTAssertEqual(fs["readTextFile"] as? Bool, false)
        XCTAssertEqual(fs["writeTextFile"] as? Bool, false)
    }

    func testInitializedNotificationHasNoID() throws {
        let line = AGYACPClient.initializedLine()
        let object = try Self.jsonObject(from: line)
        XCTAssertEqual(object["method"] as? String, "initialized")
        XCTAssertNil(object["id"], "通知不能带 id，否则会被当成请求响应")
    }

    // MARK: - 2. 响应解析与 chunk 累积

    func testParsesResponseAndMessageChunks() throws {
        let responseLine = #"{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn","usage":{"tokens":12}}}"#
        guard case .response(let id, let result, let error) = AGYACPClient.parseLine(responseLine) else {
            return XCTFail("终态响应应解析为 .response")
        }
        XCTAssertEqual(id, 4)
        XCTAssertNil(error)
        XCTAssertEqual(result?["stopReason"] as? String, "end_turn")

        let chunkLine = """
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"你好"}}}}
        """
        guard case .messageChunk(let text) = AGYACPClient.parseLine(chunkLine) else {
            return XCTFail("agent_message_chunk 应解析为 .messageChunk")
        }
        XCTAssertEqual(text, "你好")

        // 其他 update 类型（thought / tool_call）不能当正文吐给用户
        let otherLine = """
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-1","update":{"sessionUpdate":"thought","content":{"type":"text","text":"内部思考"}}}}
        """
        guard case .notification(let method) = AGYACPClient.parseLine(otherLine) else {
            return XCTFail("非正文 update 应解析为 .notification")
        }
        XCTAssertEqual(method, "session/update")
    }

    func testAccumulatesChunksInOrder() {
        let chunks = ["你", "好", "，", "世界"]
        XCTAssertEqual(AGYACPClient.accumulatedText(chunks), "你好，世界")
        XCTAssertEqual(AGYACPClient.accumulatedText([]), "")
    }

    func testResultTextFallbackWhenNoChunks() {
        XCTAssertEqual(
            AGYACPClient.resultText(["stopReason": "end_turn", "text": "fallback"]),
            "fallback"
        )
        XCTAssertEqual(
            AGYACPClient.resultText(["response": "fallback2"]),
            "fallback2"
        )
        XCTAssertNil(AGYACPClient.resultText(["stopReason": "end_turn"]))
    }

    func testMalformedLineIsReported() {
        guard case .malformed(let raw) = AGYACPClient.parseLine("not json") else {
            return XCTFail("非法行应解析为 .malformed")
        }
        XCTAssertEqual(raw, "not json")
    }

    func testLineBufferHandlesPartialAndMultipleLines() {
        var buffer = Data()
        let first = AGYACPClient.splitLines(buffer: &buffer, newData: Data("line1\npar".utf8))
        XCTAssertEqual(first, ["line1"])
        let second = AGYACPClient.splitLines(buffer: &buffer, newData: Data("tial\nline3\n".utf8))
        XCTAssertEqual(second, ["partial", "line3"])
        XCTAssertTrue(buffer.isEmpty)
    }

    // MARK: - 3. 错误响应

    func testRPCErrorResponseAndMapping() throws {
        let line = #"{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"unknown model"}}"#
        guard case .response(let id, let result, let error) = AGYACPClient.parseLine(line) else {
            return XCTFail("错误响应应解析为 .response")
        }
        XCTAssertEqual(id, 3)
        XCTAssertNil(result)
        let errorDict = try XCTUnwrap(error)
        XCTAssertEqual(
            AGYACPClient.rpcError(from: errorDict),
            .rpcError(code: -32602, message: "unknown model")
        )
    }

    // MARK: - 4. 旧模型 ID 映射

    func testLegacyModelIDsMapToCurrentDefault() {
        let legacy = [
            "gemini-3.8-flash-high", "gemini-3.7-flash-high", "gemini-3.1-pro-high",
            "claude-sonnet-4-6", "claude-opus-4-6-thinking"
        ]
        for id in legacy {
            XCTAssertEqual(
                TranslationProvider.normalizedAGyModelID(id),
                "gemini-4-hydrogen-high",
                "旧 ID \(id) 必须映射到当前默认模型"
            )
        }
    }

    func testCurrentModelIDsArePreserved() {
        for id in TranslationProvider.availableAGyModels {
            XCTAssertEqual(TranslationProvider.normalizedAGyModelID(id), id)
        }
    }

    func testEmptyModelUsesDefaultAndUnknownModelIsPreserved() {
        XCTAssertEqual(TranslationProvider.normalizedAGyModelID(nil), "gemini-4-hydrogen-high")
        XCTAssertEqual(TranslationProvider.normalizedAGyModelID("  "), "gemini-4-hydrogen-high")
        XCTAssertEqual(
            TranslationProvider.normalizedAGyModelID("future-model-id"),
            "future-model-id",
            "未知的新模型应原样透传，避免未来 agy 升级后还需要改 App"
        )
    }

    func testDefaultModelIsCurrentHydrogenID() {
        XCTAssertEqual(TranslationProvider.agyCLI.defaultModel, "gemini-4-hydrogen-high")
    }

    func testPermissionRequestsAreNotMisroutedAsResponsesAndAreDenied() throws {
        let line = #"{"jsonrpc":"2.0","id":"permission-1","method":"session/request_permission","params":{}}"#
        guard case .request(let id, let method) = AGYACPClient.parseLine(line) else {
            return XCTFail("server requests must not enter the bootstrap response router")
        }
        XCTAssertEqual(id as? String, "permission-1")
        let reply = try Self.jsonObject(from: AGYACPClient.deniedRequestLine(id: id, method: method))
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        let outcome = try XCTUnwrap(result["outcome"] as? [String: String])
        XCTAssertEqual(outcome["outcome"], "cancelled")
        let unsupported = try Self.jsonObject(from: AGYACPClient.deniedRequestLine(id: 99, method: "terminal/create"))
        XCTAssertNotNil(unsupported["error"])
    }

    func testFakeACPColdStartAndResetBothSendFirstPrompt() async throws {
        let fixture = try FakeACP(), client = AGYACPClient()
        defer { client.reset(); fixture.clean() }
        let first = try await bounded { try await client.prompt("first", model: nil, customExecutable: fixture.executable.path) }
        XCTAssertEqual(first, "first")
        client.reset()
        let second = try await bounded { try await client.prompt("second", model: nil, customExecutable: fixture.executable.path) }
        XCTAssertEqual(second, "second")
    }

    func testChangingExecutableDoesNotReusePreviousACPProcess() async throws {
        let first = try FakeACP(), second = try FakeACP(), client = AGYACPClient()
        defer { client.reset(); first.clean(); second.clean() }
        _ = try await bounded { try await client.prompt("first", model: nil, customExecutable: first.executable.path) }
        _ = try await bounded { try await client.prompt("second", model: nil, customExecutable: second.executable.path) }
        XCTAssertTrue(second.events.contains("session/prompt:second"))
        XCTAssertFalse(first.events.contains("session/prompt:second"))
    }

    func testFakeACPSetModelFailureResolvesPromptInsteadOfHanging() async throws {
        let fixture = try FakeACP(), client = AGYACPClient()
        defer { client.reset(); fixture.clean() }
        do {
            _ = try await bounded { try await client.prompt("test", model: "bad", customExecutable: fixture.executable.path) }
            XCTFail("model rejection must be propagated")
        } catch {
            XCTAssertEqual(error as? AGYACPClient.ProtocolError, .rpcError(code: -32602, message: "bad model"))
        }
        let recovered = try await bounded { try await client.prompt("recovered", model: nil, customExecutable: fixture.executable.path) }
        XCTAssertEqual(recovered, "recovered")
    }

    func testFakeACPRejectsToolsWithoutSkipPermissionsFlag() async throws {
        let fixture = try FakeACP(), client = AGYACPClient()
        defer { client.reset(); fixture.clean() }
        let result = try await bounded { try await client.prompt("permission", model: nil, customExecutable: fixture.executable.path) }
        XCTAssertEqual(result, "denied")
    }

    func testCancellingQueuedPromptDoesNotCancelActivePrompt() async throws {
        let fixture = try FakeACP(), client = AGYACPClient()
        defer { client.reset(); fixture.clean() }
        let active = Task { try await client.prompt("wait", model: nil, customExecutable: fixture.executable.path) }
        defer { active.cancel() }
        try await waitFor { fixture.events.contains("session/prompt:wait") }
        let queued = Task { try await client.prompt("queued", model: nil, customExecutable: fixture.executable.path) }
        defer { queued.cancel() }
        try await waitFor { client.queuedPromptCount == 1 }
        queued.cancel()
        do { _ = try await bounded { try await queued.value }; XCTFail("queued request must cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(client.hasActivePrompt, "cancelling a queued request must not terminate the unrelated active one")
        active.cancel()
        do { _ = try await bounded { try await active.value }; XCTFail("active request must cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(client.hasActivePrompt)
    }

    func testCancellationDuringHandshakeDoesNotLeakContinuation() async throws {
        let fixture = try FakeACP(slowBootstrap: true), client = AGYACPClient()
        defer { client.reset(); fixture.clean() }
        let task = Task { try await client.prompt("test", model: nil, customExecutable: fixture.executable.path) }
        defer { task.cancel() }
        try await waitFor { fixture.events.contains("initialize") }
        task.cancel()
        do { _ = try await bounded { try await task.value }; XCTFail("handshake cancellation must return") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(client.hasActivePrompt)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(3)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        guard condition() else { throw URLError(.timedOut) }
    }

    private func bounded(_ operation: @Sendable @escaping () async throws -> String) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await operation() }
            group.addTask { try await Task.sleep(nanoseconds: 3_000_000_000); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            let result = try await group.next()
            return try XCTUnwrap(result)
        }
    }

    /// Local stdio-only test server: no real agy, network, Apple Events, user defaults or caches.
    private struct FakeACP: Sendable {
        let directory: URL
        let executable: URL
        init(slowBootstrap: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            executable = directory.appendingPathComponent("fake-acp")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = """
            #!/usr/bin/python3
            import json, os, sys
            if '--dangerously-skip-permissions' in sys.argv:
                sys.exit(3)
            directory = os.path.dirname(os.path.realpath(__file__))
            prompt_id = None
            def respond(id, result):
                print(json.dumps({'jsonrpc': '2.0', 'id': id, 'result': result}), flush=True)
            for line in sys.stdin:
                msg = json.loads(line)
                method = msg.get('method', '')
                params = msg.get('params', {})
                text = params.get('prompt', [{}])[0].get('text', '')
                with open(os.path.join(directory, 'events'), 'a') as events:
                    events.write(method + ':' + text + '\\n')
                if method == 'initialize':
                    if not os.path.exists(os.path.join(directory, 'slow')):
                        respond(msg['id'], {})
                elif method == 'session/new':
                    respond(msg['id'], {'sessionId': 'fake-session'})
                elif method == 'session/set_model':
                    if params['modelId'] == 'bad':
                        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'error': {'code': -32602, 'message': 'bad model'}}), flush=True)
                    else:
                        respond(msg['id'], {})
                elif method == 'session/prompt':
                    if text == 'permission':
                        prompt_id = msg['id']
                        print(json.dumps({'jsonrpc': '2.0', 'id': 'permission-1', 'method': 'session/request_permission', 'params': {}}), flush=True)
                    elif text != 'wait':
                        respond(msg['id'], {'text': text, 'stopReason': 'end_turn'})
                elif msg.get('id') == 'permission-1':
                    if msg.get('result', {}).get('outcome', {}).get('outcome') == 'cancelled':
                        respond(prompt_id, {'text': 'denied', 'stopReason': 'end_turn'})
                    else:
                        sys.exit(4)
            """
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            if slowBootstrap { try Data().write(to: directory.appendingPathComponent("slow")) }
        }
        var events: String { (try? String(contentsOf: directory.appendingPathComponent("events"), encoding: .utf8)) ?? "" }
        func clean() { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Helpers

    private static func jsonObject(from line: String) throws -> [String: Any] {
        let trimmed = line.trimmingCharacters(in: .newlines)
        let data = try XCTUnwrap(trimmed.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
