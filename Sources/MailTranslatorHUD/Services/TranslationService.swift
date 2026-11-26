import Foundation
import NaturalLanguage

public final class TranslationService: Sendable {
    public static let shared = TranslationService()

    private let customSession: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 300
        self.customSession = URLSession(configuration: config)
    }

    /// 智能检测文本是否为中文（排除日文假名与韩文，结合 CJK 汉字密度与系统级 NLP 语言识别）
    public static func isChineseText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let sample = String(trimmed.prefix(2000))
        var cjkCount = 0
        var validCharCount = 0

        for scalar in sample.unicodeScalars {
            // 排除假名 (日文 Hiragana 0x3040...0x309F, Katakana 0x30A0...0x30FF)
            if (0x3040...0x309F).contains(scalar.value) || (0x30A0...0x30FF).contains(scalar.value) {
                return false
            }
            // 排除韩文 (Hangul Syllables 0xAC00...0xD7AF, Jamo 0x1100...0x11FF)
            if (0xAC00...0xD7AF).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value) {
                return false
            }

            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            validCharCount += 1

            // 汉字范围: 常用汉字 0x4E00...0x9FFF, 扩展A 0x3400...0x4DBF, 扩展B 0x20000...0x2A6DF
            if (0x4E00...0x9FFF).contains(scalar.value) ||
               (0x3400...0x4DBF).contains(scalar.value) ||
               (0x20000...0x2A6DF).contains(scalar.value) {
                cjkCount += 1
            }
        }

        guard validCharCount > 0 else { return false }
        let cjkRatio = Double(cjkCount) / Double(validCharCount)

        // 汉字比例超过 18% 判定为中文
        if cjkRatio >= 0.18 {
            return true
        }

        // 双重核验：调用 Apple 系统级 NaturalLanguage 框架
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        if let dominant = recognizer.dominantLanguage {
            return dominant == .simplifiedChinese || dominant == .traditionalChinese
        }

        return false
    }

    // MARK: - 文本智能清洗与段落分段（含免责声明剪枝）

    /// 识别邮件末尾常见的通用合规法律免责、退订及模板噪声行
    private func isDisclaimerOrFooterLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("confidentiality notice") ||
            lower.contains("this e-mail and any files transmitted") ||
            lower.contains("this email and any files transmitted") ||
            lower.contains("the information contained in this message is") ||
            lower.contains("if you are not the intended recipient") ||
            lower.contains("please notify the sender immediately") ||
            lower.contains("unsubscribe from this list") ||
            lower.contains("click here to unsubscribe") ||
            lower.contains("to unsubscribe, please") ||
            lower.contains("this email was sent to") ||
            lower.contains("view our privacy policy") ||
            lower.contains("all rights reserved.") {
            return true
        }
        return false
    }

    /// 将纯文本智能清洗与分段，保持段落自然独立与对齐，并剔除法律免责与模板噪声
    public func splitIntoParagraphs(text: String) -> [EmailParagraph] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let rawLines = normalized.components(separatedBy: "\n")
        var cleanedLines: [String] = []

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "￼" ||
                trimmed.lowercased() == "view in browser" ||
                trimmed.lowercased().starts(with: "to view this email as a web page") ||
                isDisclaimerOrFooterLine(trimmed) {
                continue
            }
            cleanedLines.append(trimmed)
        }

        var paragraphs: [String] = []
        var currentLines: [String] = []

        func flushCurrent() {
            let joined = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                paragraphs.append(joined)
            }
            currentLines.removeAll()
        }

        for line in cleanedLines {
            if line.isEmpty {
                flushCurrent()
                continue
            }

            let isList = isListItemLine(line)
            let isGreeting = isGreetingLine(line)
            let isSignoff = isSignoffLine(line)
            let isHeader = isSectionHeaderLine(line)

            if isList || isGreeting || isSignoff || isHeader {
                flushCurrent()
                currentLines.append(line)
                if isGreeting || isHeader || isSignoff {
                    flushCurrent()
                }
            } else {
                if currentLines.isEmpty {
                    currentLines.append(line)
                } else {
                    let prevLine = currentLines.last!
                    let prevTrimmed = prevLine.trimmingCharacters(in: .whitespaces)
                    let prevEndsWithPunctuation = prevTrimmed.hasSuffix(".") || prevTrimmed.hasSuffix("!") || prevTrimmed.hasSuffix("?")
                        || prevTrimmed.hasSuffix("。") || prevTrimmed.hasSuffix("！") || prevTrimmed.hasSuffix("？")
                        || prevTrimmed.hasSuffix(":") || prevTrimmed.hasSuffix("：") || prevTrimmed.hasSuffix(";") || prevTrimmed.hasSuffix("；")

                    if prevEndsWithPunctuation {
                        flushCurrent()
                        currentLines.append(line)
                    } else {
                        let isPrevCJK = prevTrimmed.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
                        let isCurrCJK = line.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }

                        if isPrevCJK || isCurrCJK {
                            currentLines[currentLines.count - 1] = prevLine + line
                        } else {
                            currentLines[currentLines.count - 1] = prevLine + " " + line
                        }
                    }
                }
            }
        }
        flushCurrent()

        let validParagraphs = paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if validParagraphs.isEmpty {
            return [EmailParagraph(original: "(正文为空)")]
        }

        return validParagraphs.map { EmailParagraph(original: $0) }
    }

    private func isListItemLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("+ ") || trimmed.hasPrefix("— ") {
            return true
        }
        if let regex = try? NSRegularExpression(pattern: #"^(\d{1,3}[\.\)]|[\(\[]\d{1,3}[\)\]]|[a-zA-Z][\.\)])\s+"#) {
            let range = NSRange(location: 0, length: trimmed.utf16.count)
            if regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    private func isGreetingLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count > 60 { return false }
        let lower = trimmed.lowercased()
        let prefixes = ["hi ", "hi,", "hello ", "hello,", "dear ", "hey ", "good morning", "good afternoon", "good evening", "greetings"]
        for p in prefixes {
            if lower.hasPrefix(p) { return true }
        }
        let zhPrefixes = ["尊敬的", "您好", "各位好", "大家好", "致：", "致:"]
        for p in zhPrefixes {
            if trimmed.hasPrefix(p) { return true }
        }
        return false
    }

    private func isSignoffLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count > 50 { return false }
        let lower = trimmed.lowercased()
        let signoffs = ["best regards", "warm regards", "regards", "best,", "best.", "thanks,", "thanks.", "thank you,", "thank you.", "sincerely", "cheers", "yours faithfully", "yours sincerely"]
        for s in signoffs {
            if lower.hasPrefix(s) { return true }
        }
        let zhSignoffs = ["此致", "祝好", "顺祝商祺", "顺祝", "商祺"]
        for s in zhSignoffs {
            if trimmed.hasPrefix(s) { return true }
        }
        return false
    }

    private func isSectionHeaderLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 3 && trimmed.count <= 45 && (trimmed.hasSuffix(":") || trimmed.hasSuffix("：")) {
            return true
        }
        return false
    }

    // MARK: - 核心逐段流水线流式翻译

    /// 逐段流水线流式翻译：
    /// 一段接一段顺序流式推进，文字像打字机一样一段一段出来
    /// 既不影响前面已翻译段落的阅读，也大幅降低单段延迟，杜绝段落对齐错乱
    public func translateEmailSegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        // 1. 检查 LRU 内存缓存（0ms 秒开）
        //    键含 provider / 模型指纹：换模型后同一封邮件不会再命中上一模型的旧译文
        let cacheKey = MailCacheService.makeCacheKey(
            mailId: message.id,
            content: message.rawContent,
            targetLang: targetLang,
            fingerprint: TranslationFingerprint(config: config)
        )
        if let cached = MailCacheService.shared.get(key: cacheKey) {
            for (index, para) in cached.paragraphs.enumerated() {
                if let trans = para.translated {
                    onParagraphComplete(index, trans)
                }
            }
            onProgressUpdate(cached.paragraphs.count, cached.paragraphs.count)
            onSummaryUpdate(cached.summary, cached.actionItems, cached.replySuggestions)
            return cached
        }

        // 2. Mock 演示模式
        if config.provider == .mock {
            return try await executeMockSegmentStreaming(
                message: message,
                targetLang: targetLang,
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        }

        // 3. 本地 AGy CLI 模式
        if config.provider == .agyCLI {
            return try await executeAGySegmentStreaming(
                message: message,
                targetLang: targetLang,
                config: config,
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        }

        // 4. 若无 API Key 走 Mock 演示
        if config.apiKey.trimmingCharacters(in: .whitespaces).isEmpty {
            return try await executeMockSegmentStreaming(
                message: message,
                targetLang: targetLang,
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        }

        // 5. 真实大模型 API：逐段流式出字 + 后台并发摘要提炼
        return try await executeAPISegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            cacheKey: cacheKey,
            onParagraphChunk: onParagraphChunk,
            onParagraphComplete: onParagraphComplete,
            onProgressUpdate: onProgressUpdate,
            onSummaryUpdate: onSummaryUpdate
        )
    }

    /// 兼容老接口
    public func translateEmailProgressive(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        onParagraphUpdate: @Sendable @escaping (Int, String) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        try await translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphChunk: { _, _ in },
            onParagraphComplete: onParagraphUpdate,
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: onSummaryUpdate
        )
    }

    public func translateEmail(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> EmailMessage {
        try await translateEmailProgressive(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in }
        )
    }

    // MARK: - 大模型逐段流式流水线执行

    private func executeAPISegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        var updatedMessage = message
        let totalCount = message.paragraphs.count

        // 后台并发启动摘要与建议提炼任务（不阻塞正文出字）
        let summaryTask = Task { () -> (String?, [String], [ReplySuggestion]) in
            do {
                return try await self.requestSummaryAndSuggestions(
                    message: message,
                    targetLang: targetLang,
                    config: config
                )
            } catch {
                return (nil, [], [])
            }
        }

        // ⚡️ 核心：段落批量通道 (Batch Pipeline)
        // 14 段邮件不再发 14 个并发请求，而是每 6 段一批，ceil(14/6)=3 个请求：
        // 既避开 provider 的并发限流，也把「N 次模型冷启动」压成 3 次。
        // 批内段号必须一一对应，由 BatchTranslation.alignedTexts 校验；任一批不可用即整体回退原文。
        let translatedTexts: [String]
        do {
            translatedTexts = try await BatchTranslation.translate(
                paragraphs: message.paragraphs.map(\.original),
                targetLang: targetLang,
                client: LLMClient(config: config)
            )
        } catch {
            // 用户切走邮件不是「批失败」：取消必须原样上抛，由调用方静默结束。
            // 若把取消也当成失败回退原文，整封邮件会把「原文」当译文写进缓存，
            // 下次命中缓存就永远不再翻译（译文与原文逐字节相同）。
            // 注意：URLSession 取消时抛的是 URLError(.cancelled) 而不是 CancellationError，
            // 所以这里只能靠 Task.isCancelled 判定，不能按错误类型判定。
            if Task.isCancelled { throw CancellationError() }

            // 与原有逐段 catch 的语义一致：真正拿不到译文的段落回退为原文。
            // 半译半原文会让双语对照错位，所以整批失败即整封回退。
            translatedTexts = message.paragraphs.map(\.original)
        }

        // 展现层：译文已一次性批量就绪，这里只负责按顺序丝滑打字涌现
        for index in 0..<totalCount {
            onProgressUpdate(index + 1, totalCount)
            let transText = index < translatedTexts.count
                ? translatedTexts[index]
                : updatedMessage.paragraphs[index].original

            // 按块平滑打字流出（10ms/块，单段最多 150 块 = 1.5 秒）。
            // 逐字 10ms 时一段 3000 字要打 30 秒，整封长邮件能拖到几分钟；切块后节奏封顶，
            // 短段落仍逐字涌现。切块不丢字、不改顺序，回放拼接回去与 `transText` 逐字符一致。
            let plan = TypewriterPlan.make(characterCount: transText.count)
            for chunk in plan.chunks(of: transText) {
                try? await Task.sleep(nanoseconds: plan.delayNanos)
                onParagraphChunk(index, chunk)
            }

            updatedMessage.paragraphs[index].translated = transText
            updatedMessage.paragraphs[index].isLoading = false
            onParagraphComplete(index, transText)

            // 每段打完留存 60ms 节奏间隔
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        // 等待后台摘要完成
        let (summary, actions, suggestions) = await summaryTask.value
        updatedMessage.summary = summary
        updatedMessage.actionItems = actions
        updatedMessage.replySuggestions = suggestions
        updatedMessage.isSummaryLoading = false

        onSummaryUpdate(summary, actions, suggestions)

        // 途中被取消时同样不落缓存：此时消息里可能就是「回退的原文」，
        // 一旦持久化，用户重开这封邮件就是 0ms 缓存命中，翻译永远不再发生。
        try Task.checkCancellation()
        MailCacheService.shared.set(key: cacheKey, message: updatedMessage, targetLang: targetLang)
        return updatedMessage
    }

    /// 单段极速获取：直接发送轻量 prompt，获取纯净翻译文本
    ///
    /// 当前无调用点：正文改由 `BatchTranslation` 的段落批量通道产出，本方法仅保留待后续清理。
    private func fetchSingleParagraphTranslation(
        text: String,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }

        var endpoint = config.apiEndpoint.trimmingCharacters(in: .whitespaces)
        if endpoint.isEmpty {
            endpoint = config.provider.defaultBaseURL
        }
        if endpoint.hasSuffix("/") {
            endpoint = String(endpoint.dropLast())
        }
        if !endpoint.hasSuffix("/chat/completions") {
            endpoint += "/chat/completions"
        }

        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let systemPrompt = """
        你是一个精准高效的商务邮件翻译引擎。
        请将输入的内容直接翻译为【\(targetLang.displayName)】。
        【要求】：仅输出翻译后的文字本身，严禁输出任何前后缀解释、问候或多余标记。
        """

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "temperature": 0.2
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (data, response) = try await customSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "TranslationService", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "单段并发 API 异常 (\(httpResponse.statusCode))"])
        }

        struct FastChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        if let decoded = try? JSONDecoder().decode(FastChatResponse.self, from: data),
           let content = decoded.choices.first?.message.content {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return ""
    }

    /// 单段极速流式翻译：Prompt 极小，TTFT 低至 200~400ms，文字逐字流式打字机涌出
    private func streamSingleParagraph(
        text: String,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        onChunk: @Sendable @escaping (String) -> Void
    ) async throws -> String {
        var endpoint = config.apiEndpoint.trimmingCharacters(in: .whitespaces)
        if endpoint.hasSuffix("/") {
            endpoint = String(endpoint.dropLast())
        }
        if !endpoint.hasSuffix("/chat/completions") {
            endpoint += "/chat/completions"
        }

        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 45

        let systemPrompt = """
        你是一个精准高效的商务邮件翻译引擎。
        请将输入的内容直接翻译为【\(targetLang.displayName)】。
        【要求】：仅输出翻译后的文字本身，严禁输出任何前后缀解释、问候或多余标记。
        """

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "temperature": 0.2,
            "stream": true
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (asyncBytes, response) = try await customSession.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "TranslationService", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "单段流式 API 异常 (\(httpResponse.statusCode))"])
        }

        var fullResult = ""
        for try await line in asyncBytes.lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let dataStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if dataStr == "[DONE]" { break }

            guard let jsonData = dataStr.data(using: .utf8),
                  let chunk = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let choices = chunk["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else {
                continue
            }

            fullResult += content
            onChunk(content)
        }

        return fullResult.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 阶段 2：轻量提炼摘要与回复建议 (快速返回 ~200 tokens)
    public func requestSummaryAndSuggestions(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> (summary: String?, actionItems: [String], suggestions: [ReplySuggestion]) {
        var endpoint = config.apiEndpoint.trimmingCharacters(in: .whitespaces)
        if endpoint.isEmpty {
            endpoint = config.provider.defaultBaseURL
        }
        if endpoint.hasSuffix("/") {
            endpoint = String(endpoint.dropLast())
        }
        if !endpoint.hasSuffix("/chat/completions") {
            endpoint += "/chat/completions"
        }

        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 45

        let systemPrompt = """
        你是一个最高级别的邮件沟通分析助理。
        请根据邮件内容生成结构化摘要与智能回复建议。请直接输出合法的 JSON 对象，无需多余文字：
        {
          "summary": "一句话核心速览（目标语言：\(targetLang.displayName)）",
          "actionItems": ["待办项1", "待办项2"],
          "replySuggestions": [
            {"tone": "积极同意 / 推进", "text": "回复草稿1..."},
            {"tone": "委婉推辞 / 暂缓", "text": "回复草稿2..."},
            {"tone": "请求澄清 / 细节", "text": "回复草稿3..."}
          ]
        }
        回复草稿请使用适合发送给原作者的语言（若原文为英语则草稿用专业地道英文）。
        """

        let promptContent = """
        发件人: \(message.sender)
        主题: \(message.subject)
        邮件正文节选:
        \(message.paragraphs.prefix(6).map { $0.original }.joined(separator: "\n\n"))
        """

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": promptContent]
            ],
            "temperature": 0.2,
            "response_format": ["type": "json_object"]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (data, response) = try await customSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            return (nil, [], [])
        }

        struct FastSummaryResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        guard let decoded = try? JSONDecoder().decode(FastSummaryResponse.self, from: data),
              let contentString = decoded.choices.first?.message.content else {
            return (nil, [], [])
        }

        struct ParsedSummary: Decodable {
            let summary: String?
            let actionItems: [String]?
            struct Suggestion: Decodable {
                let tone: String
                let text: String
            }
            let replySuggestions: [Suggestion]?
        }

        let cleanJSON = Self.extractJSONString(from: contentString)
        guard let innerData = cleanJSON.data(using: .utf8),
              let result = try? JSONDecoder().decode(ParsedSummary.self, from: innerData) else {
            return (nil, [], [])
        }

        let suggestions = (result.replySuggestions ?? []).map {
            ReplySuggestion(tone: $0.tone, text: $0.text)
        }

        return (result.summary, result.actionItems ?? [], suggestions)
    }

    // MARK: - Mock 与 AGy 模式

    private func executeMockSegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        var updated = message
        let totalCount = message.paragraphs.count

        for i in 0..<totalCount {
            onProgressUpdate(i + 1, totalCount)
            let orig = updated.paragraphs[i].original
            let prefix = "[译文 - \(targetLang.displayName)] "
            let fullTrans = prefix + orig

            // 模拟平滑逐字打字机流式输出
            for char in fullTrans {
                try? await Task.sleep(nanoseconds: 12_000_000) // 12ms 逐字涌出
                onParagraphChunk(i, String(char))
            }

            updated.paragraphs[i].translated = fullTrans
            updated.paragraphs[i].isLoading = false
            onParagraphComplete(i, fullTrans)
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        updated.summary = "【演示模式】此邮件主要讨论了关于「\(message.subject)」的业务协作与进度同步，未发现紧急阻碍。"
        updated.actionItems = [
            "确认邮件中提及的方案排期与交付物规格",
            "在本周五下午 5:00 前答复发件人"
        ]
        updated.replySuggestions = [
            ReplySuggestion(
                tone: "积极接受 (Accept)",
                text: "Hi \(message.sender.components(separatedBy: "<").first ?? "there"),\n\nThank you for reaching out regarding \(message.subject). I have reviewed the details and everything looks good on my end. Let's proceed as planned.\n\nBest regards,"
            ),
            ReplySuggestion(
                tone: "索取细节 (Request Details)",
                text: "Hi \(message.sender.components(separatedBy: "<").first ?? "there"),\n\nThanks for the update. Could you please clarify a few more details regarding the deliverables before we finalize? Appreciate your support.\n\nBest regards,"
            ),
            ReplySuggestion(
                tone: "委婉推辞 (Decline / Postpone)",
                text: "Hi \(message.sender.components(separatedBy: "<").first ?? "there"),\n\nThank you for the note. Currently our schedule is fully committed, but I will review this again next week and follow up.\n\nBest regards,"
            )
        ]
        updated.isSummaryLoading = false

        onSummaryUpdate(updated.summary, updated.actionItems, updated.replySuggestions)
        MailCacheService.shared.set(key: cacheKey, message: updated, targetLang: targetLang)
        return updated
    }

    private func executeAGySegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        var updated = message
        let totalCount = message.paragraphs.count

        let systemPrompt = """
        你是一个精准高效的商务邮件逐段翻译引擎。
        请将输入的邮件段落翻译为【\(targetLang.displayName)】。每一段翻译前标注 [P1]、[P2]...，严格 1:1 对齐，不要输出任何多余废话。
        """

        var formattedInput = ""
        for (i, p) in message.paragraphs.enumerated() {
            formattedInput += "[P\(i + 1)]\n\(p.original)\n\n"
        }

        let fullPrompt = "\(systemPrompt)\n\n\(formattedInput)"
        let rawOutput = try await executeAGyCommand(
            prompt: fullPrompt,
            model: config.modelName.isEmpty ? nil : config.modelName,
            customExecutable: config.agyPath.isEmpty ? nil : config.agyPath
        )

        let tagRegex = try NSRegularExpression(pattern: #"\[P(\d+)\]"#)
        let nsString = rawOutput as NSString
        let matches = tagRegex.matches(in: rawOutput, options: [], range: NSRange(location: 0, length: nsString.length))

        var parsedParagraphs: [Int: String] = [:]
        for i in 0..<matches.count {
            let cur = matches[i]
            let pNum = Int(nsString.substring(with: cur.range(at: 1))) ?? (i + 1)
            let pIdx = pNum - 1
            guard pIdx < totalCount else { continue }

            let endLoc = (i + 1 < matches.count) ? matches[i + 1].range.lowerBound : nsString.length
            let length = endLoc - cur.range.upperBound
            if length > 0 {
                let trans = nsString.substring(with: NSRange(location: cur.range.upperBound, length: length)).trimmingCharacters(in: .whitespacesAndNewlines)
                parsedParagraphs[pIdx] = trans
            }
        }

        // 核心：严格一段一段推进，文字一段一段如打字机涌出！
        for i in 0..<totalCount {
            onProgressUpdate(i + 1, totalCount)
            let transText = parsedParagraphs[i] ?? updated.paragraphs[i].original

            // 逐字平滑打字流出（10ms/字），每一字立刻驱动界面更新
            for char in transText {
                try? await Task.sleep(nanoseconds: 10_000_000)
                onParagraphChunk(i, String(char))
            }

            updated.paragraphs[i].translated = transText
            updated.paragraphs[i].isLoading = false
            onParagraphComplete(i, transText)

            // 每段打完后停顿 80ms，节奏清晰可读
            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        let summaryPrompt = """
        请根据以下邮件生成 JSON 格式摘要与回复建议：
        发件人: \(message.sender)
        主题: \(message.subject)
        正文: \(message.paragraphs.prefix(4).map { $0.original }.joined(separator: "\n"))

        输出格式:
        {"summary": "...", "actionItems": [...], "replySuggestions": [{"tone": "...", "text": "..."}]}
        """
        if let summaryOut = try? await executeAGyCommand(
            prompt: summaryPrompt,
            model: config.modelName.isEmpty ? nil : config.modelName,
            customExecutable: config.agyPath.isEmpty ? nil : config.agyPath
        ) {
            let clean = Self.extractJSONString(from: summaryOut)
            if let data = clean.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                updated.summary = json["summary"] as? String
                updated.actionItems = (json["actionItems"] as? [String]) ?? []
                if let rawSugg = json["replySuggestions"] as? [[String: String]] {
                    updated.replySuggestions = rawSugg.compactMap {
                        guard let tone = $0["tone"], let text = $0["text"] else { return nil }
                        return ReplySuggestion(tone: tone, text: text)
                    }
                }
                onSummaryUpdate(updated.summary, updated.actionItems, updated.replySuggestions)
            }
        }

        MailCacheService.shared.set(key: cacheKey, message: updated, targetLang: targetLang)
        return updated
    }

    private static func extractJSONString(from rawText: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let startRange = trimmed.range(of: "```json"),
           let endRange = trimmed.range(of: "```", range: startRange.upperBound..<trimmed.endIndex) {
            return trimmed[startRange.upperBound..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let startRange = trimmed.range(of: "```"),
                  let endRange = trimmed.range(of: "```", range: startRange.upperBound..<trimmed.endIndex) {
            return trimmed[startRange.upperBound..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let firstBrace = trimmed.firstIndex(of: "{"),
           let lastBrace = trimmed.lastIndex(of: "}"),
           firstBrace < lastBrace {
            return String(trimmed[firstBrace...lastBrace])
        }
        return trimmed
    }

    public func executeAGyCommand(
        prompt: String,
        model: String?,
        customExecutable: String?
    ) async throws -> String {
        let fileManager = FileManager.default
        let executablePath: String

        if let custom = customExecutable, !custom.trimmingCharacters(in: .whitespaces).isEmpty {
            executablePath = (custom as NSString).expandingTildeInPath
        } else if let detected = AppSettings.detectLocalAGyPath() {
            executablePath = detected
        } else {
            executablePath = "agy"
        }

        if executablePath != "agy" && !fileManager.isExecutableFile(atPath: executablePath) {
            throw NSError(
                domain: "TranslationService",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "在路径 '\(executablePath)' 未找到可执行的 agy CLI 工具，请检查安装或偏好设置中的路径。"]
            )
        }

        var arguments = [
            "-p", prompt,
            "--output-format", "json",
            "--dangerously-skip-permissions",
            "--disable-slash-commands"
        ]

        if let model = model, !model.trimmingCharacters(in: .whitespaces).isEmpty {
            arguments.append(contentsOf: ["--model", model])
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()

                if executablePath.contains("/") {
                    process.executableURL = URL(fileURLWithPath: executablePath)
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    arguments = [executablePath] + arguments
                }

                process.arguments = arguments
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                var env = ProcessInfo.processInfo.environment
                let home = env["HOME"] ?? ("~" as NSString).expandingTildeInPath
                let searchPaths = [
                    "\(home)/.local/bin",
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                    "/usr/bin",
                    "/bin",
                    "/usr/sbin",
                    "/sbin"
                ]
                let currentPath = env["PATH"] ?? ""
                env["PATH"] = (searchPaths + [currentPath]).joined(separator: ":")
                process.environment = env

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: NSError(
                        domain: "TranslationService",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: "启动 AGy CLI 失败: \(error.localizedDescription)"]
                    ))
                    return
                }

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()

                let stdoutString = String(data: stdoutData, encoding: .utf8) ?? ""
                let stderrString = String(data: stderrData, encoding: .utf8) ?? ""

                if process.terminationStatus != 0 {
                    let errMessage = stderrString.isEmpty ? stdoutString : stderrString
                    continuation.resume(throwing: NSError(
                        domain: "TranslationService",
                        code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "AGy CLI 执行异常 (退出码 \(process.terminationStatus)): \(errMessage)"]
                    ))
                    return
                }

                struct AGyJSONOutput: Decodable {
                    let conversation_id: String?
                    let status: String?
                    let response: String?
                    let error: String?
                }

                if let jsonData = stdoutString.data(using: .utf8),
                   let agyResult = try? JSONDecoder().decode(AGyJSONOutput.self, from: jsonData) {
                    if let err = agyResult.error, !err.isEmpty {
                        continuation.resume(throwing: NSError(
                            domain: "TranslationService",
                            code: -4,
                            userInfo: [NSLocalizedDescriptionKey: "AGy 报告错误: \(err)"]
                        ))
                        return
                    }
                    if let response = agyResult.response, !response.isEmpty {
                        continuation.resume(returning: response)
                        return
                    }
                }

                if !stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continuation.resume(returning: stdoutString)
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "TranslationService",
                        code: -5,
                        userInfo: [NSLocalizedDescriptionKey: "AGy CLI 输出了空内容。stderr: \(stderrString)"]
                    ))
                }
            }
        }
    }
}
