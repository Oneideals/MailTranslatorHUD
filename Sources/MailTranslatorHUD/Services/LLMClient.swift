import Foundation
import CryptoKit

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
    case streamingUnavailable
    case invalidStream
    case incompleteStream
    case responseTooLarge
}

/// 无副作用的 OpenAI 兼容 chat/completions 客户端
///
/// 三个纯函数（endpoint 归一化 / 系统提示词 / 响应解码）与网络层分开，
/// 网络层通过 `DataTask` 注入 —— 测试与 `BatchTranslation` 都因此不需要真实网络即可覆盖
/// 「endpoint 拼错」「非 2xx」「返回非 JSON」这些现有代码会静默吞掉的失败路径。
public struct LLMClient: Sendable {
    /// 可注入的网络实现：默认使用共享连接池，测试传闭包即可完全离线
    public typealias DataTask = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let chatCompletionsPath = "/chat/completions"
    /// 正文/SSE/摘要共享常驻连接池；协议由 URLSession 自动协商。
    private static let networkSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config, delegate: TranslationNetworkMetrics(), delegateQueue: nil)
    }()

    private let config: TranslationConfig
    /// 传输方先交付响应头，再逐行等待回调；false 立即结束。无需额外后台 producer Task。
    public typealias StreamTask = @Sendable (
        URLRequest,
        @Sendable (HTTPURLResponse) async throws -> Void,
        @Sendable (String) async throws -> Bool
    ) async throws -> Void

    private let dataTask: DataTask
    private let streamTask: StreamTask?
    public let runtime: ProviderRuntime
    public let providerKey: String

    public init(config: TranslationConfig, dataTask: DataTask? = nil,
                streamTask: StreamTask? = nil, runtime: ProviderRuntime = .shared) {
        self.config = config
        self.runtime = runtime
        let endpoint = Self.chatCompletionsURL(from: config.apiEndpoint, provider: config.provider)?.absoluteString ?? config.apiEndpoint
        let identity = [config.provider.rawValue, endpoint, config.modelName, config.apiKey].joined(separator: "\u{1f}")
        self.providerKey = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        self.dataTask = dataTask ?? { request in try await Self.networkSession.data(for: request) }
        // 只注入 DataTask 的测试绝不意外访问真实网络。
        self.streamTask = streamTask ?? (dataTask == nil ? Self.nativeStream : nil)
    }

    private static let nativeStream: StreamTask = { request, onResponse, onLine in
        let (bytes, response) = try await Self.networkSession.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        try await onResponse(http)
        try await StreamingLineReader.consume(bytes, onLine: onLine)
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
        timeout: TimeInterval,
        maxConcurrentRequests: Int? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let capabilities = await runtime.capabilities(for: providerKey)
        let useJSONMode = responseFormatJSON && capabilities.jsonMode != false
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
        if useJSONMode {
            body["response_format"] = ["type": "json_object"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // Summary and compatibility callers share the same permits and rate-limit state as body requests.
        try await runtime.acquire(for: providerKey, configured: maxConcurrentRequests ?? config.maxConcurrentRequests)
        let data: Data
        do {
            let result = try await dataTask(request)
            try Task.checkCancellation()
            guard let http = result.1 as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            data = result.0
            try await validateTranslationResponse(http)
            if data.count > 2_000_000 { throw LLMError.responseTooLarge }
            await runtime.release(for: providerKey)
        } catch {
            await runtime.release(for: providerKey)
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if useJSONMode, case LLMError.badStatus(let status) = error, [400, 422].contains(status) {
                await runtime.recordJSONMode(false, for: providerKey)
                // Release before the format fallback, otherwise a one-permit client deadlocks itself.
                return try await chat(messages: messages, responseFormatJSON: false, timeout: timeout,
                                      maxConcurrentRequests: maxConcurrentRequests)
            }
            throw error
        }

        // `decodeChatContent` 已去空白：解不出正文或正文为空，都当作 emptyContent 报出去，不再静默返回空串
        guard let content = Self.decodeChatContent(data), !content.isEmpty else {
            throw LLMError.emptyContent
        }
        return content
    }

    /// 真实业务请求顺带探测能力；400/422 只进行有界格式回退，不掩盖鉴权或限流错误。
    public func chatForTranslation(
        messages: [ChatMessage], mode: TranslationStreamingMode,
        onDelta: @Sendable @escaping (String) async throws -> Void = { _ in }
    ) async throws -> String {
        let capabilities = await runtime.capabilities(for: providerKey)
        var stream = mode != .disabled && capabilities.streaming != false && streamTask != nil
        if mode == .required {
            guard streamTask != nil else { throw LLMError.streamingUnavailable }
            stream = true
        }
        var jsonMode = capabilities.jsonMode != false
        for _ in 0..<3 {
            try Task.checkCancellation()
            try await runtime.acquire(for: providerKey, configured: config.maxConcurrentRequests)
            do {
                let request = try translationRequest(messages: messages, streaming: stream, jsonMode: jsonMode)
                if stream, let streamTask {
                    let accumulator = StreamAccumulator(onDelta: onDelta)
                    try await streamTask(request, { response in
                        try await self.validateTranslationResponse(response)
                        await accumulator.header(response)
                    }, { line in try await accumulator.receive(line) })
                    try Task.checkCancellation()
                    let (content, wasSSE) = try await accumulator.finish()
                    await runtime.recordStreaming(wasSSE, for: providerKey)
                    if mode == .required && !wasSSE { throw LLMError.streamingUnavailable }
                    await runtime.release(for: providerKey)
                    return content
                }
                let (data, response) = try await dataTask(request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                try await validateTranslationResponse(http)
                if data.count > 2_000_000 { throw LLMError.responseTooLarge }
                guard let content = Self.decodeChatContent(data), !content.isEmpty else { throw LLMError.emptyContent }
                await runtime.release(for: providerKey)
                return content
            } catch {
                await runtime.release(for: providerKey)
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                let unsupported: Bool
                if case LLMError.badStatus(let status) = error {
                    unsupported = [400, 404, 405, 406, 415, 422, 501].contains(status)
                } else { unsupported = error as? LLMError == .invalidStream }
                // 400/422 也可能只是 JSON 格式参数不受支持，先去掉它再判断流式能力。
                if case LLMError.badStatus(let status) = error, [400, 422].contains(status), jsonMode {
                    jsonMode = false
                    await runtime.recordJSONMode(false, for: providerKey)
                    continue
                }
                if unsupported && stream && mode == .automatic {
                    stream = false
                    await runtime.recordStreaming(false, for: providerKey)
                    continue
                }
                throw error
            }
        }
        throw LLMError.streamingUnavailable
    }

    private func translationRequest(messages: [ChatMessage], streaming: Bool, jsonMode: Bool) throws -> URLRequest {
        guard let url = Self.chatCompletionsURL(from: config.apiEndpoint, provider: config.provider) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = BatchTranslation.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        if streaming { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        var body: [String: Any] = ["model": config.modelName,
                                  "messages": messages.map { ["role": $0.role, "content": $0.content] },
                                  "temperature": 0.2]
        if streaming { body["stream"] = true }
        if jsonMode { body["response_format"] = ["type": "json_object"] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func validateTranslationResponse(_ response: HTTPURLResponse) async throws {
        if response.statusCode == 429 {
            await runtime.recordRateLimit(for: providerKey, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        guard (200...299).contains(response.statusCode) else { throw LLMError.badStatus(response.statusCode) }
    }

    private actor StreamAccumulator {
        private var decoder = SSEChatDecoder()
        private var raw = ""
        private var hasHeader = false
        private var jsonResponse = false
        private let onDelta: @Sendable (String) async throws -> Void
        init(onDelta: @Sendable @escaping (String) async throws -> Void) { self.onDelta = onDelta }
        func header(_ response: HTTPURLResponse) {
            hasHeader = true
            jsonResponse = response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("application/json") == true
        }
        func receive(_ line: String) async throws -> Bool {
            try Task.checkCancellation()
            guard hasHeader else { throw LLMError.invalidStream }
            if jsonResponse && line.hasPrefix("data:") { jsonResponse = false; raw = "" }
            // Proxies sometimes omit/mislabel Content-Type while returning a normal chat envelope.
            if !decoder.receivedEvent && raw.isEmpty && line.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
                jsonResponse = true
            }
            if jsonResponse {
                raw += line + "\n"
                if raw.utf8.count > 2_000_000 { throw LLMError.responseTooLarge }
                return true
            }
            if let delta = try decoder.line(line) { try await onDelta(delta) }
            return !decoder.finished
        }
        func finish() async throws -> (String, Bool) {
            try Task.checkCancellation()
            guard hasHeader else { throw LLMError.invalidStream }
            if jsonResponse {
                guard let content = LLMClient.decodeChatContent(Data(raw.utf8)), !content.isEmpty else { throw LLMError.emptyContent }
                return (content, false)
            }
            if let delta = try decoder.flush() { try await onDelta(delta) }
            guard decoder.receivedEvent else { throw LLMError.invalidStream }
            return (try decoder.checkedContent(), true)
        }
    }

}
