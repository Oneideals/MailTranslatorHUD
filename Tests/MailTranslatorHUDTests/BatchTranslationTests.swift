import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死 `BatchTranslation` 的分块、提示词、批内对齐校验，以及「一封 14 段的邮件只发 3 个请求」：
///
/// 现有实现是「N 段 = N 个并发请求」，一旦模型少回/错序一段，双语对照就整篇串位，
/// 而 14 个并发请求本身也容易撞 provider 限流导致部分段落静默退回原文。
/// 这些点没有任何现有测试覆盖，所以这里逐个钉死。
/// 测试不访问真实网络：所有 HTTP 行为都由注入的 `LLMClient.DataTask` 提供。
final class BatchTranslationTests: XCTestCase {

    // MARK: - 夹具

    private func makeConfig() -> TranslationConfig {
        TranslationConfig(
            provider: .deepseek,
            apiEndpoint: "https://api.deepseek.com/v1",
            apiKey: "test-key",
            modelName: "deepseek-chat"
        )
    }

    /// 静态方法：注入的 `DataTask` 是 `@Sendable` 闭包，用类型名静态调用才不会捕获非 Sendable 的 XCTestCase。
    private static func makeHTTPResponse(url: URL, status: Int) -> HTTPURLResponse {
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            fatalError("HTTPURLResponse 构造失败（url=\(url), status=\(status)），测试夹具不成立")
        }
        return response
    }

    /// 捕获注入 `DataTask` 收到的请求。
    /// `DataTask` 是 `@Sendable` 闭包，写外部状态必须经由引用类型；`translate` 是顺序 await 的，
    /// 这里仍加锁，避免日后改成并发批次时出现数据竞争。
    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [URLRequest] = []

        func append(_ request: URLRequest) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(request)
        }

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    /// 取出请求体里发给模型的提示词（`translate` 每批只发一条 user 消息）
    private static func userPrompt(from request: URLRequest) throws -> String {
        let body = try XCTUnwrap(request.httpBody, "批量翻译请求必须带 httpBody")
        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any],
            "httpBody 必须是 JSON 对象"
        )
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]], "body 必须含 messages 数组")
        return try XCTUnwrap(
            messages.last?["content"] as? String,
            "messages 的最后一条必须是发给模型的提示词"
        )
    }

    /// 从提示词的【待翻译段落】区块里解析出 `0. 段落0` 这样的编号行
    private static func numberedLines(in prompt: String) -> [(index: Int, text: String)] {
        // `.anchorsMatchLines` 属于 NSRegularExpression.Options（构造期），不是 MatchingOptions（匹配期）
        guard let regex = try? NSRegularExpression(
            pattern: #"^(\d+)\. (.*)$"#,
            options: [.anchorsMatchLines]
        ) else { return [] }
        let range = NSRange(location: 0, length: (prompt as NSString).length)
        return regex
            .matches(in: prompt, options: [], range: range)
            .compactMap { match in
                guard let indexRange = Range(match.range(at: 1), in: prompt),
                      let textRange = Range(match.range(at: 2), in: prompt),
                      let index = Int(prompt[indexRange]) else {
                    return nil
                }
                return (index, String(prompt[textRange]))
            }
    }

    // MARK: - 1. 分块：14 段 → [6, 6, 2]

    func testChunked() {
        let items = (0..<14).map { "段落\($0)" }

        XCTAssertEqual(
            BatchTranslation.maxParagraphsPerBatch,
            6,
            "每批段数上限必须是 6（Global Constraints），实际为 \(BatchTranslation.maxParagraphsPerBatch)"
        )

        let chunks = BatchTranslation.chunked(items)
        XCTAssertEqual(
            chunks.map(\.count),
            [6, 6, 2],
            "14 段必须切成 [6, 6, 2]，实际为 \(chunks.map(\.count))"
        )
        XCTAssertEqual(
            chunks.flatMap { $0 },
            items,
            "分块不得丢段、不得改序，否则拼回去的译文会整篇错位"
        )

        XCTAssertEqual(
            BatchTranslation.chunked([Int]()).count,
            0,
            "空数组必须切成 0 块"
        )
        XCTAssertEqual(
            BatchTranslation.chunked([1, 2, 3], size: 6).map(\.count),
            [3],
            "不足一批时只产出一块"
        )
        XCTAssertEqual(
            BatchTranslation.chunked([1, 2, 3], size: 0).map(\.count),
            [3],
            "size <= 0 不得死循环，退化为整块一次"
        )
    }

    // MARK: - 2. 提示词：段号从 0 起一一编号 + 要求 JSON

    func testPromptNumbersParagraphs() {
        let paragraphs = [
            "Dear team",
            "Please review the attached budget before Friday.",
            "Best regards"
        ]
        let prompt = BatchTranslation.prompt(targetLang: .zhHans, paragraphs: paragraphs)

        for (index, paragraph) in paragraphs.enumerated() {
            XCTAssertTrue(
                prompt.contains("\(index). \(paragraph)"),
                "提示词必须用「段号. 原文」逐段编号（找不到 \(index). \(paragraph)），实际为：\(prompt)"
            )
        }
        XCTAssertTrue(
            prompt.contains("JSON"),
            "提示词必须明确要求 JSON 输出，实际为：\(prompt)"
        )
        XCTAssertTrue(
            prompt.contains(#"{"translations":[{"index":0,"text":"#),
            "提示词必须给出 {\"translations\":[{\"index\":0,\"text\":\"...\"}]} 这个具体骨架，实际为：\(prompt)"
        )
        XCTAssertTrue(
            prompt.contains("一一对应"),
            "提示词必须要求 index 与输入段落一一对应，实际为：\(prompt)"
        )
        XCTAssertTrue(
            prompt.contains("简体中文"),
            "提示词必须带上目标语言显示名，实际为：\(prompt)"
        )

        // 需求条目不能用「1. 」这种数字编号，否则模型与解析器会把需求当段落
        let requirementsBlock = prompt.components(separatedBy: "【待翻译段落】").first ?? prompt
        XCTAssertFalse(
            requirementsBlock.contains("\n1. "),
            "需求条目不得使用数字编号，避免与段落编号混淆，实际为：\(requirementsBlock)"
        )
    }

    // MARK: - 3. 对齐：乱序响应按 index 还原

    func testAlignedTextsInOrder() throws {
        let response = BatchTranslationResponse(translations: [
            .init(index: 2, text: " 第三段 "),
            .init(index: 0, text: "第一段"),
            .init(index: 1, text: "第二段")
        ])

        let texts = try BatchTranslation.alignedTexts(response, expectedCount: 3)
        XCTAssertEqual(
            texts,
            ["第一段", "第二段", "第三段"],
            "必须按 index 0/1/2 还原顺序，实际为 \(texts)"
        )

        // 空响应 + 0 段是合法组合；先取值再断言，因为 XCTAssertEqual 的 autoclosure 不接收 throws
        let emptyTexts = try BatchTranslation.alignedTexts(
            BatchTranslationResponse(translations: []),
            expectedCount: 0
        )
        XCTAssertEqual(emptyTexts, [], "0 段对应 0 条译文")
    }

    // MARK: - 4. 对齐：缺段必须抛错

    func testAlignedTextsMissingIndexThrows() {
        let missingMiddle = BatchTranslationResponse(translations: [
            .init(index: 0, text: "第一段"),
            .init(index: 2, text: "第三段")
        ])

        XCTAssertThrowsError(
            try BatchTranslation.alignedTexts(missingMiddle, expectedCount: 3),
            "缺 index 1 必须抛错，否则第 1 段会静默拿到空串或别人的译文"
        ) { error in
            XCTAssertEqual(
                error as? BatchTranslationError,
                .missingIndex(1),
                "缺段错误必须指出缺的是 index 1，实际为 \(error)"
            )
        }

        XCTAssertThrowsError(
            try BatchTranslation.alignedTexts(BatchTranslationResponse(translations: []), expectedCount: 2),
            "模型返回空 translations 时必须抛错，而不是返回空数组让整篇译文塌掉"
        )
    }

    // MARK: - 5. 对齐：越界 / 重复 / 空译文一律拒绝

    func testAlignedTextsRejectsMalformed() {
        let negativeIndex = BatchTranslationResponse(translations: [.init(index: -1, text: "越界")])
        XCTAssertThrowsError(
            try BatchTranslation.alignedTexts(negativeIndex, expectedCount: 1),
            "index 为 -1 必须抛错"
        ) { error in
            XCTAssertEqual(
                error as? BatchTranslationError,
                .indexOutOfRange(index: -1, expectedCount: 1),
                "越界错误必须带出真实 index，实际为 \(error)"
            )
        }

        let beyondCount = BatchTranslationResponse(translations: [
            .init(index: 0, text: "第一段"),
            .init(index: 2, text: "越界")
        ])
        XCTAssertThrowsError(
            try BatchTranslation.alignedTexts(beyondCount, expectedCount: 2),
            "index >= expectedCount 必须抛错，否则会把多余段落塞进数组尾部"
        ) { error in
            XCTAssertEqual(
                error as? BatchTranslationError,
                .indexOutOfRange(index: 2, expectedCount: 2),
                "越界错误必须带出真实 index 与期望段数，实际为 \(error)"
            )
        }

        let duplicated = BatchTranslationResponse(translations: [
            .init(index: 0, text: "第一段"),
            .init(index: 0, text: "又来一遍")
        ])
        XCTAssertThrowsError(
            try BatchTranslation.alignedTexts(duplicated, expectedCount: 2),
            "重复 index 必须抛错，否则会有一段静默丢失"
        ) { error in
            XCTAssertEqual(
                error as? BatchTranslationError,
                .duplicateIndex(0),
                "重复段号错误必须带出 index，实际为 \(error)"
            )
        }

        let blank = BatchTranslationResponse(translations: [.init(index: 0, text: "   \n ")])
        XCTAssertThrowsError(
            try BatchTranslation.alignedTexts(blank, expectedCount: 1),
            "空白译文必须抛错，不能让双语对照出现一段空白"
        ) { error in
            XCTAssertEqual(
                error as? BatchTranslationError,
                .emptyText(index: 0),
                "空译文错误必须带出 index，实际为 \(error)"
            )
        }
    }

    // MARK: - 6. 成批网络路径：14 段 ≤ 3 个请求，且每段译文落回自己的段号

    func testTranslateUsesAtMostThreeRequests() async throws {
        let log = RequestLog()
        let paragraphs = (0..<14).map { "段落\($0)" }

        let client = LLMClient(
            config: makeConfig(),
            dataTask: { request in
                log.append(request)
                let url = request.url ?? URL(string: "https://api.deepseek.com/v1/chat/completions")!

                // 按提示词里出现的段号回译文：故意倒序（钉死对齐）+ 外面套 ```json 代码块（钉死容错）
                let prompt = try BatchTranslationTests.userPrompt(from: request)
                let paragraphsBlock = prompt.components(separatedBy: "【待翻译段落】").last ?? prompt
                let reversedItems: [[String: Any]] = BatchTranslationTests.numberedLines(in: paragraphsBlock)
                    .reversed()
                    .map { pair in
                        ["index": pair.index, "text": "【译】" + pair.text]
                    }
                let payload = try JSONSerialization.data(withJSONObject: ["translations": reversedItems])
                let translatedJSON = String(decoding: payload, as: UTF8.self)
                let content = "```json\n\(translatedJSON)\n```"

                let envelope: [String: Any] = [
                    "choices": [
                        ["message": ["role": "assistant", "content": content]]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: envelope)

                // 这里用 200 + 合法 choices 信封，模拟真实 OpenAI 兼容响应
                return (data, BatchTranslationTests.makeHTTPResponse(url: url, status: 200))
            }
        )

        let texts = try await BatchTranslation.translate(
            paragraphs: paragraphs,
            targetLang: .zhHans,
            client: client
        )

        XCTAssertLessThanOrEqual(
            log.requests.count,
            3,
            "14 段必须真的分 3 批（ceil(14/6)），实际发了 \(log.requests.count) 个请求"
        )
        XCTAssertEqual(
            log.requests.count,
            3,
            "14 段按每批 6 段分批应恰好 3 个请求，实际发了 \(log.requests.count) 个"
        )
        XCTAssertEqual(
            texts.count,
            paragraphs.count,
            "译文条数必须与段数一致（\(paragraphs.count)），实际为 \(texts.count)"
        )
        XCTAssertEqual(
            texts,
            paragraphs.map { "【译】" + $0 },
            "每段译文必须落回自己的段号：响应倒序 + 代码块包裹也要对齐，实际为 \(texts)"
        )

        // Global Constraints：批量请求必须声明 JSON 模式且超时 60 秒
        let firstRequest = try XCTUnwrap(log.requests.first, "注入的 DataTask 没有收到任何请求")
        XCTAssertEqual(
            firstRequest.timeoutInterval,
            60,
            accuracy: 0.001,
            "批量请求超时必须为 60 秒（Global Constraints），实际为 \(firstRequest.timeoutInterval)"
        )
        let firstBodyData = try XCTUnwrap(firstRequest.httpBody, "批量请求必须带 httpBody")
        let firstBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: firstBodyData) as? [String: Any],
            "httpBody 必须是 JSON 对象"
        )
        let responseFormat = try XCTUnwrap(
            firstBody["response_format"] as? [String: Any],
            "批量翻译必须要求 JSON 输出（response_format）"
        )
        XCTAssertEqual(
            responseFormat["type"] as? String,
            "json_object",
            "response_format.type 必须是 json_object"
        )
    }
}
