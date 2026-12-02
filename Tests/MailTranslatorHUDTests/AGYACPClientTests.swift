import Foundation
import XCTest
import MailTranslatorHUD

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

    // MARK: - Helpers

    private static func jsonObject(from line: String) throws -> [String: Any] {
        let trimmed = line.trimmingCharacters(in: .newlines)
        let data = try XCTUnwrap(trimmed.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
