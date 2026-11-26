import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死 `LLMClient` 的纯函数与可注入网络：
/// endpoint 归一化、系统提示词、OpenAI 响应解码、以及「非 2xx / 空内容必须抛错而不是静默返回空串」。
///
/// 这些点全部是现有代码静默出错却没有测试覆盖的地方（3000 字长段落、换模型读到旧译文、
/// endpoint 拼错静默返回空串）。测试不访问真实网络：所有 HTTP 行为都由注入的 `DataTask` 提供。
final class LLMClientTests: XCTestCase {

    // MARK: - 夹具

    private func makeConfig(
        provider: TranslationProvider = .deepseek,
        apiEndpoint: String = "https://api.deepseek.com/v1",
        apiKey: String = "test-key",
        modelName: String = "deepseek-chat"
    ) -> TranslationConfig {
        TranslationConfig(
            provider: provider,
            apiEndpoint: apiEndpoint,
            apiKey: apiKey,
            modelName: modelName
        )
    }

    /// 静态方法：注入的 `DataTask` 是 `@Sendable` 闭包，用类型名静态调用才不会捕获非 Sendable 的 XCTestCase。
    private static func makeHTTPResponse(
        url: URL,
        status: Int,
        headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            fatalError("HTTPURLResponse 构造失败（url=\(url), status=\(status)），测试夹具不成立")
        }
        return response
    }

    /// 捕获注入 `DataTask` 收到的请求。
    /// `DataTask` 是 `@Sendable` 闭包，写外部状态必须经由引用类型；测试只在 `await chat(...)`
    /// 返回之后才读 `requests`，不存在真实并发读写，因此 `@unchecked Sendable` 是准确的。
    private final class RequestRecorder: @unchecked Sendable {
        private(set) var requests: [URLRequest] = []
        func record(_ request: URLRequest) {
            requests.append(request)
        }
    }

    private static let okBody = #"{"choices":[{"message":{"role":"assistant","content":" 你好，世界 \n"}}]}"#

    // MARK: - 1. endpoint 归一化

    func testChatCompletionsURLCases() {
        let trailingSlash = LLMClient.chatCompletionsURL(
            from: "https://api.deepseek.com/v1/",
            provider: .deepseek
        )
        XCTAssertEqual(
            trailingSlash?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions",
            "带尾斜杠的 endpoint 必须归一化到 /chat/completions，实际为 \(trailingSlash?.absoluteString ?? "nil")"
        )

        let alreadyComplete = LLMClient.chatCompletionsURL(
            from: "https://api.deepseek.com/v1/chat/completions",
            provider: .deepseek
        )
        XCTAssertEqual(
            alreadyComplete?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions",
            "已含 /chat/completions 的 endpoint 不得重复追加，实际为 \(alreadyComplete?.absoluteString ?? "nil")"
        )

        let completeWithSlash = LLMClient.chatCompletionsURL(
            from: "https://api.deepseek.com/v1/chat/completions/",
            provider: .deepseek
        )
        XCTAssertEqual(
            completeWithSlash?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions",
            "尾斜杠 + 已含 /chat/completions 时也不能追加成 .../chat/completions/chat/completions"
        )

        let emptyEndpoint = LLMClient.chatCompletionsURL(from: "", provider: .deepseek)
        XCTAssertEqual(
            emptyEndpoint?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions",
            "空 endpoint 必须回退到 provider.defaultBaseURL（\(TranslationProvider.deepseek.defaultBaseURL)），实际为 \(emptyEndpoint?.absoluteString ?? "nil")"
        )

        let whitespaceEndpoint = LLMClient.chatCompletionsURL(from: "   ", provider: .openai)
        XCTAssertEqual(
            whitespaceEndpoint?.absoluteString,
            "https://api.openai.com/v1/chat/completions",
            "只有空白的 endpoint 也要回退 defaultBaseURL，不能被当成合法 URL"
        )

        XCTAssertNil(
            LLMClient.chatCompletionsURL(from: "这不是一个合法的 URL", provider: .deepseek),
            "非法串必须返回 nil，让调用方走 URLError(.badURL) 而不是发出一个畸形请求"
        )

        XCTAssertNil(
            LLMClient.chatCompletionsURL(from: "", provider: .mock),
            "provider.defaultBaseURL 为空（.mock）时不能拼出一条没有 host 的 URL"
        )
    }

    // MARK: - 2. 系统提示词

    func testTranslationSystemPromptContainsTargetAndGlossary() throws {
        let plain = LLMClient.translationSystemPrompt(targetLang: .zhHans, glossary: nil)
        XCTAssertTrue(
            plain.contains("简体中文"),
            "提示词必须含目标语言显示名「简体中文」，实际为：\(plain)"
        )
        XCTAssertTrue(
            plain.contains("仅输出翻译后的文字本身"),
            "提示词必须含「仅输出翻译后的文字本身」这条免责声明式要求，实际为：\(plain)"
        )
        XCTAssertTrue(
            plain.contains("你是一个精准高效的商务邮件翻译引擎。"),
            "提示词首行必须沿用 TranslationService 里的原文"
        )

        // 空术语表不得凭空造出一个空的「术语表」段
        XCTAssertEqual(
            LLMClient.translationSystemPrompt(targetLang: .zhHans, glossary: [:]),
            plain,
            "空术语表与 nil 术语表必须产出完全相同的提示词"
        )

        let withGlossary = LLMClient.translationSystemPrompt(
            targetLang: .zhHans,
            glossary: ["MVP": "最小可用产品"]
        )
        XCTAssertTrue(withGlossary.contains("MVP"), "术语表的 key 必须进提示词")
        XCTAssertTrue(withGlossary.contains("最小可用产品"), "术语表的 value 必须进提示词")
        XCTAssertTrue(
            withGlossary.contains("MVP -> 最小可用产品"),
            "术语表按每行 `key -> value` 追加，实际为：\(withGlossary)"
        )
        XCTAssertTrue(
            withGlossary.contains("简体中文"),
            "挂了术语表也不能丢目标语言"
        )

        let twoTerms = LLMClient.translationSystemPrompt(
            targetLang: .en,
            glossary: ["MVP": "minimum viable product", "SLA": "service level agreement"]
        )
        XCTAssertTrue(twoTerms.contains("English"), "目标语言切换后必须跟着变")
        XCTAssertTrue(twoTerms.contains("MVP -> minimum viable product"))
        XCTAssertTrue(twoTerms.contains("SLA -> service level agreement"))
        let mvpRange = try XCTUnwrap(twoTerms.range(of: "MVP"), "提示词里找不到 MVP")
        let slaRange = try XCTUnwrap(twoTerms.range(of: "SLA"), "提示词里找不到 SLA")
        XCTAssertLessThan(
            mvpRange.lowerBound,
            slaRange.lowerBound,
            "术语表顺序必须稳定（按 key 排序），否则同一术语集的提示词会漂移"
        )
    }

    // MARK: - 3. 响应解码

    func testDecodeChatContentTrims() {
        XCTAssertEqual(
            LLMClient.decodeChatContent(Data(LLMClientTests.okBody.utf8)),
            "你好，世界",
            "合法 choices JSON 必须返回去掉首尾空白的正文"
        )

        XCTAssertNil(
            LLMClient.decodeChatContent(Data(#"{"choices":[{"message":{"role":"assistant","content":null}}]}"#.utf8)),
            "content 为 null 必须返回 nil（由 chat 转成 LLMError.emptyContent）"
        )

        XCTAssertNil(
            LLMClient.decodeChatContent(Data(#"{"choices":[]}"#.utf8)),
            "choices 为空数组必须返回 nil"
        )

        XCTAssertNil(
            LLMClient.decodeChatContent(Data("not json at all".utf8)),
            "坏 JSON 必须返回 nil，不能抛也不能返回空串"
        )

        XCTAssertNil(
            LLMClient.decodeChatContent(Data()),
            "空 Data 必须返回 nil"
        )

        XCTAssertEqual(
            LLMClient.decodeChatContent(Data(#"{"choices":[{"message":{"content":"\n  ok  \t"}}]}"#.utf8)),
            "ok",
            "解码只负责去空白；role 字段缺失不应影响正文提取"
        )
    }

    // MARK: - 4. 非 2xx

    func testChatThrowsOnNon200() async {
        let client = LLMClient(
            config: makeConfig(),
            dataTask: { request in
                let url = request.url ?? URL(string: "https://api.deepseek.com/v1/chat/completions")!
                let response = LLMClientTests.makeHTTPResponse(url: url, status: 401)
                return (Data(#"{"error":{"message":"Authentication Fails"}}"#.utf8), response)
            }
        )

        do {
            let reply = try await client.chat(
                messages: [ChatMessage(role: "user", content: "Hello there")],
                responseFormatJSON: false,
                timeout: 60
            )
            XCTFail("401 必须抛 LLMError.badStatus(401)，实际静默返回了「\(reply)」")
        } catch let error as LLMError {
            XCTAssertEqual(
                error,
                .badStatus(401),
                "非 2xx 必须带出真实状态码，实际为 \(error)"
            )
        } catch {
            XCTFail("应抛 LLMError.badStatus(401)，实际抛出 \(error)")
        }
    }

    // MARK: - 5. 请求头 / JSON 模式 / 超时

    func testChatSendsAuthorizationAndJSONMode() async throws {
        let recorder = RequestRecorder()
        let client = LLMClient(
            config: makeConfig(apiKey: "test-key", modelName: "deepseek-chat"),
            dataTask: { request in
                recorder.record(request)
                let url = request.url ?? URL(string: "https://api.deepseek.com/v1/chat/completions")!
                let response = LLMClientTests.makeHTTPResponse(
                    url: url,
                    status: 200,
                    headers: ["Content-Type": "application/json"]
                )
                return (Data(LLMClientTests.okBody.utf8), response)
            }
        )

        let messages = [
            ChatMessage(role: "system", content: "你是翻译引擎"),
            ChatMessage(role: "user", content: "Hello")
        ]

        let reply = try await client.chat(
            messages: messages,
            responseFormatJSON: true,
            timeout: 60
        )
        XCTAssertEqual(reply, "你好，世界", "chat 必须返回解码后的正文")

        // 再来一次不要求 JSON 模式的请求，用来钉死 response_format 是「按需」加上的
        _ = try await client.chat(
            messages: messages,
            responseFormatJSON: false,
            timeout: 60
        )

        XCTAssertEqual(recorder.requests.count, 2, "两次 chat 必须发出两次请求")
        guard let request = recorder.requests.first else {
            return XCTFail("注入的 DataTask 没有收到任何请求")
        }

        XCTAssertEqual(
            request.httpMethod,
            "POST",
            "chat 必须用 POST"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer test-key",
            "Authorization 必须是 Bearer <apiKey>，实际为 \(request.value(forHTTPHeaderField: "Authorization") ?? "nil")"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Content-Type"),
            "application/json",
            "Content-Type 必须是 application/json，实际为 \(request.value(forHTTPHeaderField: "Content-Type") ?? "nil")"
        )
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions",
            "请求必须打到 /chat/completions"
        )
        XCTAssertEqual(
            request.timeoutInterval,
            60,
            accuracy: 0.001,
            "timeoutInterval 必须等于调用方传入的 60 秒（Global Constraints）"
        )

        let firstBody = try XCTUnwrap(request.httpBody, "请求必须带 httpBody")
        let firstJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: firstBody) as? [String: Any],
            "httpBody 必须是 JSON 对象"
        )

        let responseFormat = try XCTUnwrap(
            firstJSON["response_format"] as? [String: Any],
            "responseFormatJSON == true 时 body 必须含 response_format"
        )
        XCTAssertEqual(
            responseFormat["type"] as? String,
            "json_object",
            "response_format.type 必须是 json_object"
        )
        XCTAssertEqual(
            (firstJSON["temperature"] as? Double) ?? -1,
            0.2,
            accuracy: 0.0001,
            "temperature 必须是 0.2"
        )
        XCTAssertEqual(
            firstJSON["model"] as? String,
            "deepseek-chat",
            "body 的 model 必须来自 TranslationConfig.modelName"
        )

        let sentMessages = try XCTUnwrap(firstJSON["messages"] as? [[String: Any]], "body 必须含 messages 数组")
        XCTAssertEqual(sentMessages.count, 2, "两条 ChatMessage 必须原样发出")
        XCTAssertEqual(sentMessages.first?["role"] as? String, "system")
        XCTAssertEqual(sentMessages.first?["content"] as? String, "你是翻译引擎")
        XCTAssertEqual(sentMessages.last?["role"] as? String, "user")
        XCTAssertEqual(sentMessages.last?["content"] as? String, "Hello")

        let secondBody = try XCTUnwrap(recorder.requests.last?.httpBody, "第二次请求必须带 httpBody")
        let secondJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: secondBody) as? [String: Any],
            "第二次 httpBody 必须是 JSON 对象"
        )
        XCTAssertNil(
            secondJSON["response_format"],
            "responseFormatJSON == false 时 body 不得含 response_format（严格 JSON 模式的模型未必支持该字段）"
        )
    }
}
