import Foundation

/// 一条 OpenAI 兼容 chat 消息
public struct ChatMessage: Sendable, Codable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// 大模型调用中**必须让调用方看得见**的失败，而不是静默返回空串
public enum LLMError: Error, Equatable {
    /// 服务端返回非 2xx（带上真实状态码，便于 UI 区分 401 鉴权失败与 429 限流）
    case badStatus(Int)
    /// 请求成功但响应里没有可用正文（choices 缺失、content 为 null 或全是空白）
    case emptyContent
}

/// 无副作用的 OpenAI 兼容 chat/completions 客户端
///
/// 三个纯函数（endpoint 归一化 / 系统提示词 / 响应解码）与网络层分开，
/// 网络层通过 `DataTask` 注入 —— 测试与 `BatchTranslation` 都因此不需要真实网络即可覆盖
/// 「endpoint 拼错」「非 2xx」「返回非 JSON」这些现有代码会静默吞掉的失败路径。
public struct LLMClient: Sendable {
    /// 可注入的网络实现：默认走 `URLSession.shared.data(for:)`，测试传闭包即可完全离线
    public typealias DataTask = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let chatCompletionsPath = "/chat/completions"

    private let config: TranslationConfig
    private let dataTask: DataTask

    public init(config: TranslationConfig, dataTask: DataTask? = nil) {
        self.config = config
        self.dataTask = dataTask ?? { request in
            try await URLSession.shared.data(for: request)
        }
    }

    // MARK: - 纯函数

    /// 把用户填的 endpoint（可能带尾斜杠、可能已含 `/chat/completions`、可能为空）归一化成可用的请求 URL
    ///
    /// 空串回退到 `provider.defaultBaseURL`；拼出的串必须具备 http(s) scheme 与非空 host，
    /// 否则返回 nil —— `URL(string:)` 对 `"这不是一个合法的 URL"` 这类串并不返回 nil（会百分号编码），
    /// 直接把这种 URL 交给 URLSession 只会得到一条难以定位的 URLError。
    public static func chatCompletionsURL(from endpoint: String, provider: TranslationProvider) -> URL? {
        var base = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            base = provider.defaultBaseURL
        }

        while base.hasSuffix("/") {
            base.removeLast()
        }
        if !base.hasSuffix(chatCompletionsPath) {
            base += chatCompletionsPath
        }

        guard let url = URL(string: base),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// 翻译系统提示词：前三行沿用 `TranslationService` 里现有的原文，术语表按每行 `key -> value` 追加
    ///
    /// 术语表按 key 排序输出，保证同一份术语表每次产出逐字节相同的提示词
    /// （字典遍历顺序不稳定，会让「看起来没变」的请求产生不同提示词）。
    public static func translationSystemPrompt(
        targetLang: TargetLanguage,
        glossary: [String: String]? = nil
    ) -> String {
        var prompt = """
        你是一个精准高效的商务邮件翻译引擎。
        请将输入的内容直接翻译为【\(targetLang.displayName)】。
        【要求】：仅输出翻译后的文字本身，严禁输出任何前后缀解释、问候或多余标记。
        """

        if let glossary, !glossary.isEmpty {
            prompt += "\n【术语表】（必须严格照此译法）："
            for key in glossary.keys.sorted() {
                guard let value = glossary[key] else { continue }
                prompt += "\n\(key) -> \(value)"
            }
        }

        return prompt
    }

    /// 从 `chat/completions` 响应里取出 `choices[0].message.content` 并去掉首尾空白
    ///
    /// 结构不符、`content` 为 null、`choices` 为空、JSON 坏掉一律返回 nil，
    /// 由 `chat` 统一转成 `LLMError.emptyContent`。
    public static func decodeChatContent(_ data: Data) -> String? {
        struct ChatCompletionResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        guard let decoded = try? JSONDecoder().decode(ChatCompletionResponse.self, from: data),
              let content = decoded.choices.first?.message.content else {
            return nil
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 网络调用

    /// 发起一次 chat/completions 请求并返回正文
    ///
    /// - Parameters:
    ///   - responseFormatJSON: 为 true 时 body 带上 `response_format: {"type": "json_object"}`；
    ///     严格 JSON 模式的模型未必支持该字段，所以只在需要结构化输出时才加。
    ///   - timeout: 请求超时（秒）。批量翻译按 Global Constraints 传 60。
    /// - Throws: `LLMError.badStatus`（非 2xx）、`LLMError.emptyContent`（响应无正文）、
    ///   以及 endpoint 非法时的 `URLError(.badURL)` / 网络层自身抛出的错误。
    public func chat(
        messages: [ChatMessage],
        responseFormatJSON: Bool,
        timeout: TimeInterval
    ) async throws -> String {
        guard let url = Self.chatCompletionsURL(from: config.apiEndpoint, provider: config.provider) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout

        var body: [String: Any] = [
            "model": config.modelName,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": 0.2
        ]
        if responseFormatJSON {
            body["response_format"] = ["type": "json_object"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await dataTask(request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw LLMError.badStatus(httpResponse.statusCode)
        }

        // `decodeChatContent` 已去空白：解不出正文或正文为空，都当作 emptyContent 报出去，不再静默返回空串
        guard let content = Self.decodeChatContent(data), !content.isEmpty else {
            throw LLMError.emptyContent
        }
        return content
    }
}
