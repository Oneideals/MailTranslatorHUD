import Foundation

public final class TranslationService: Sendable {
    public static let shared = TranslationService()

    private let customSession: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180 // 提高单次请求超时到 3 分钟，兼容深度思考大模型
        config.timeoutIntervalForResource = 300
        self.customSession = URLSession(configuration: config)
    }

    /// 将纯文本智能清洗与合并，避免过度切碎段落
    public func splitIntoParagraphs(text: String) -> [EmailParagraph] {
        let lines = text.components(separatedBy: "\n")
        var rawChunks: [String] = []
        var currentChunk: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // 过滤邮件常见无意义占位行
            if trimmed.isEmpty || trimmed == "￼" || trimmed.lowercased() == "view in browser" {
                if !currentChunk.isEmpty {
                    rawChunks.append(currentChunk.joined(separator: " "))
                    currentChunk.removeAll()
                }
            } else {
                currentChunk.append(trimmed)
            }
        }
        if !currentChunk.isEmpty {
            rawChunks.append(currentChunk.joined(separator: " "))
        }

        // 智能语义聚合：若前一个 chunk 很短（如标题或小标），与后一个 chunk 合并
        var merged: [String] = []
        var i = 0
        while i < rawChunks.count {
            var item = rawChunks[i]
            // 如果只有几个词的小标（例如 "Privacy Statement"），尝试拼接下一段
            if item.count < 35 && i + 1 < rawChunks.count {
                item = item + "\n" + rawChunks[i + 1]
                i += 1
            }
            merged.append(item)
            i += 1
        }

        let cleaned = merged
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if cleaned.isEmpty {
            return [EmailParagraph(original: "(正文为空)")]
        }

        return cleaned.map { EmailParagraph(original: $0) }
    }

    /// 核心翻译流程：执行 AI 全文翻译、提炼摘要与回复建议
    public func translateEmail(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> EmailMessage {
        // 检查是否走演示模式或未填写 API Key
        if config.provider == .mock || config.apiKey.trimmingCharacters(in: .whitespaces).isEmpty {
            return generateMockTranslation(message: message, targetLang: targetLang)
        }

        // 真实 API 请求 (OpenAI 兼容协议)
        return try await requestAIAnalysis(
            message: message,
            targetLang: targetLang,
            config: config
        )
    }

    // MARK: - 调用 OpenAI 兼容接口
    private func requestAIAnalysis(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> EmailMessage {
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
        request.timeoutInterval = 180

        let systemPrompt = """
        你是一个最高级别的邮件翻译与沟通助手。
        你的任务是：将用户的外语邮件翻译为目标语言（\(targetLang.displayName)），并提供结构化摘要与智能回复建议。
        请直接输出严格合法的 JSON 对象，无需任何前缀、后缀或多余的冗长推导：
        {
          "summary": "简明扼要的一句话摘要（核心主题与结论）",
          "actionItems": ["待办要点1", "待办要点2"],
          "translatedParagraphs": ["段落1译文", "段落2译文"],
          "replySuggestions": [
            {"tone": "积极同意 / 接受", "text": "回复草稿1..."},
            {"tone": "委婉推辞 / 暂缓", "text": "回复草稿2..."},
            {"tone": "请求更多细节 / 澄清", "text": "回复草稿3..."}
          ]
        }
        注意：
        1. translatedParagraphs 数组元素个数必须与输入的段落数组严格一一对应；
        2. 保持商务、准确、流畅的邮件语调，人名、日期、专有名词准确无误；
        3. 回复草稿请使用适合发送给原作者的语言（如原作为英语，则用专业地道英文并附带中文括号解释）。
        """

        let inputDict: [String: Any] = [
            "subject": message.subject,
            "sender": message.sender,
            "paragraphs": message.paragraphs.map { $0.original }
        ]

        let userPromptData = try JSONSerialization.data(withJSONObject: inputDict, options: .prettyPrinted)
        let userPromptString = String(data: userPromptData, encoding: .utf8) ?? message.rawContent

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPromptString]
            ],
            "temperature": 0.2,
            "response_format": ["type": "json_object"]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (data, response) = try await customSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let errorText = String(data: data, encoding: .utf8) ?? "未知响应"
            throw NSError(domain: "TranslationService", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "API 返回错误 (\(httpResponse.statusCode)): \(errorText)"])
        }

        struct ChatCompletionResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard let contentString = decoded.choices.first?.message.content, !contentString.isEmpty else {
            throw NSError(domain: "TranslationService", code: -1, userInfo: [NSLocalizedDescriptionKey: "AI 未返回有效内容"])
        }

        struct ParsedResult: Decodable {
            let summary: String?
            let actionItems: [String]?
            let translatedParagraphs: [String]?
            struct Suggestion: Decodable {
                let tone: String
                let text: String
            }
            let replySuggestions: [Suggestion]?
        }

        guard let innerData = contentString.data(using: .utf8),
              let result = try? JSONDecoder().decode(ParsedResult.self, from: innerData) else {
            var fallback = message
            fallback.summary = "翻译完成"
            for i in 0..<fallback.paragraphs.count {
                fallback.paragraphs[i].translated = contentString
            }
            return fallback
        }

        var finalMessage = message
        finalMessage.summary = result.summary
        finalMessage.actionItems = result.actionItems ?? []

        if let transList = result.translatedParagraphs {
            for (index, trans) in transList.enumerated() {
                if index < finalMessage.paragraphs.count {
                    finalMessage.paragraphs[index].translated = trans
                }
            }
        }

        if let suggestions = result.replySuggestions {
            finalMessage.replySuggestions = suggestions.map {
                ReplySuggestion(tone: $0.tone, text: $0.text)
            }
        }

        return finalMessage
    }

    // MARK: - 智能 Mock 演示模式（无需 API Key）
    private func generateMockTranslation(
        message: EmailMessage,
        targetLang: TargetLanguage
    ) -> EmailMessage {
        var updated = message
        updated.summary = "【演示模式】此邮件主要讨论了关于「\(message.subject)」的业务协作与进度同步，未发现紧急阻碍。"
        updated.actionItems = [
            "确认邮件中提及的方案排期与交付物规格",
            "在本周五下午 5:00 前答复发件人"
        ]

        for i in 0..<updated.paragraphs.count {
            let orig = updated.paragraphs[i].original
            updated.paragraphs[i].translated = "[译文 - \(targetLang.displayName)] " + orig
        }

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

        return updated
    }
}
