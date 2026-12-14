import Foundation

/// 一批段落翻译的响应体：`{"translations":[{"index":0,"text":"..."}]}`
///
/// `index` 是**批内**段号（从 0 起），不是整封邮件里的段号：每批独立校验一一对应，
/// 跨批拼接由 `BatchTranslation.translate` 负责。这样某一批返回脏数据时只会让那一批报错，
/// 而不会被拼成一篇错位的译文。
public struct BatchTranslationResponse: Decodable {
    /// 单段译文
    public struct Item: Decodable {
        /// 批内段号，必须落在 `0..<该批段数`
        public let index: Int
        /// 该段译文正文
        public let text: String

        public init(index: Int, text: String) {
            self.index = index
            self.text = text
        }
    }

    public let translations: [Item]

    public init(translations: [Item]) {
        self.translations = translations
    }
}

/// 批量翻译通道抛出的可诊断错误
///
/// 每一种都对应「模型返回的结构不可用」的一种具体形态，调用方据此决定降级为原文，
/// 而不是拿到一篇悄悄错位的译文。
public enum BatchTranslationError: Error, Equatable {
    /// 段号越界：模型编出了不存在的段号
    case indexOutOfRange(index: Int, expectedCount: Int)
    /// 段号重复：模型把同一段译了两遍
    case duplicateIndex(Int)
    /// 漏段：模型少返回了这一段
    case missingIndex(Int)
    /// 空译文：该段只有空白，填进双语对照就是一片空白
    case emptyText(index: Int)
    /// 响应正文里抽不出合法 JSON（带上原文前 200 字符便于定位）
    case invalidResponseJSON(String)
    /// 期望段数为负，属于调用方 bug
    case invalidExpectedCount(Int)
}

/// 段落批量翻译通道：把「N 段 = N 次请求」收敛为「每 6 段 1 次请求」
///
/// 原实现按段落并发发 N 个请求：14 段邮件就是 14 个并发请求，既容易撞 provider 限流，
/// 又让每段的失败互相独立（部分段静默退回原文，双语对照看起来像翻译错乱）。
/// 这里按 `maxParagraphsPerBatch` 分批、默认两路受控并发，靠 `index` 校验批内一一对应，
/// 完成一批即通知界面，任一批不可用即取消剩余任务并整体抛错。
public enum BatchTranslation {
    /// 每批最多 6 段（Global Constraints：每批最多 6 段）
    public static let maxParagraphsPerBatch = 6

    /// 批量请求超时（秒）（Global Constraints：`request.timeoutInterval = 60`）
    public static let requestTimeout: TimeInterval = 60

    /// 提示词里【待翻译段落】区块的起始标记
    static let paragraphsMarker = "【待翻译段落】"

    // MARK: - 分块

    /// 把数组按 `size` 切成连续块：14 段 → `[[6], [6], [2]]`（按块内元素个数计）
    ///
    /// `size <= 0` 会让循环无法推进，这里退化为「整块一次」，绝不返回死循环或空结果。
    public static func chunked<T>(_ items: [T], size: Int = maxParagraphsPerBatch) -> [[T]] {
        guard size > 0, items.count > size else {
            return items.isEmpty ? [] : [items]
        }

        var chunks: [[T]] = []
        chunks.reserveCapacity((items.count + size - 1) / size)

        var start = 0
        while start < items.count {
            let end = min(start + size, items.count)
            chunks.append(Array(items[start..<end]))
            start = end
        }
        return chunks
    }

    // MARK: - 提示词

    /// 组装批量翻译提示词：逐段从 0 编号，并要求模型按同一编号返回 JSON
    ///
    /// 段内换行压成空格：否则一个跨行段落会占用多行，模型很容易把续行当成新段落，编号随即错位。
    /// 「要求」条目刻意不用 `1. ` 这种数字编号，避免与段落编号混淆。
    public static func prompt(targetLang: TargetLanguage, paragraphs: [String]) -> String {
        let numbered = paragraphs
            .enumerated()
            .map { index, paragraph in
                let singleLine = paragraph
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return "\n\(index). \(singleLine)"
            }
            .joined()

        let lastIndex = max(paragraphs.count - 1, 0)

        return """
        你是一个精准高效的商务邮件翻译引擎。
        请把下面编号的 \(paragraphs.count) 个段落分别翻译为【\(targetLang.displayName)】。
        【输出格式】只输出如下结构的 JSON 对象，不要输出任何解释，不要包 Markdown 代码块：
        {"translations":[{"index":0,"text":"第一段译文"},{"index":1,"text":"第二段译文"}]}
        【要求】
        - translations 的条数必须等于 \(paragraphs.count)，index 取 0 到 \(lastIndex)，与输入段号一一对应，不得增删、重排或合并段落；
        - text 只放该段的译文本身，不要带段号、引号、括号或任何前后缀解释；
        - 即使某段只是列表项、问候语或签名，也要单独成条返回。
        \(paragraphsMarker)\(numbered)
        """
    }

    // MARK: - 批内对齐

    /// 把一批响应按 `index` 还原成 `0..<expectedCount` 顺序的译文数组
    ///
    /// 越界、重复、漏段、空译文全部抛错：这四种形态任何一种被放过，双语对照都会错位或空白，
    /// 而用户看到的是「翻译完成了」。
    public static func alignedTexts(
        _ response: BatchTranslationResponse,
        expectedCount: Int
    ) throws -> [String] {
        guard expectedCount >= 0 else {
            throw BatchTranslationError.invalidExpectedCount(expectedCount)
        }

        var slots = [String?](repeating: nil, count: expectedCount)

        for item in response.translations {
            guard item.index >= 0, item.index < expectedCount else {
                throw BatchTranslationError.indexOutOfRange(index: item.index, expectedCount: expectedCount)
            }
            guard slots[item.index] == nil else {
                throw BatchTranslationError.duplicateIndex(item.index)
            }
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw BatchTranslationError.emptyText(index: item.index)
            }
            slots[item.index] = text
        }

        var texts: [String] = []
        texts.reserveCapacity(expectedCount)
        for index in 0..<expectedCount {
            guard let text = slots[index] else {
                throw BatchTranslationError.missingIndex(index)
            }
            texts.append(text)
        }
        return texts
    }

    // MARK: - 批量翻译

    /// 分批翻译整封邮件的段落，返回与入参一一对应的译文数组
    ///
    /// 默认两路并发，每批完成立即通知；最终结果仍按原邮件顺序排列。
    /// 回调在父任务中依次等待，避免 UI 更新晚于函数返回。任一批失败取消剩余请求，
    /// 保留既有整封降级契约；取消不是翻译失败，必须直接上抛。
    public static func translate(
        paragraphs: [String],
        targetLang: TargetLanguage,
        client: LLMClient,
        maxConcurrentRequests: Int = 2,
        onBatchComplete: @Sendable (Int, [String]) async -> Void = { _, _ in }
    ) async throws -> [String] {
        try Task.checkCancellation()
        guard !paragraphs.isEmpty else { return [] }
        let batches = chunked(paragraphs)
        let concurrency = min(4, max(1, maxConcurrentRequests))

        return try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            var nextBatch = 0
            var translated = Array(repeating: "", count: paragraphs.count)

            func submit(_ index: Int) {
                let chunk = batches[index]
                group.addTask {
                    try Task.checkCancellation()
                    let raw = try await client.chat(
                        messages: [ChatMessage(role: "user", content: prompt(targetLang: targetLang, paragraphs: chunk))],
                        responseFormatJSON: true,
                        timeout: requestTimeout,
                        maxConcurrentRequests: concurrency
                    )
                    try Task.checkCancellation()
                    let response: BatchTranslationResponse
                    do {
                        response = try JSONDecoder().decode(BatchTranslationResponse.self, from: jsonObjectData(from: raw))
                    } catch {
                        throw BatchTranslationError.invalidResponseJSON(String(raw.prefix(200)))
                    }
                    return (index * maxParagraphsPerBatch, try alignedTexts(response, expectedCount: chunk.count))
                }
            }

            for _ in 0..<min(concurrency, batches.count) {
                submit(nextBatch)
                nextBatch += 1
            }

            do {
                while let (startIndex, texts) = try await group.next() {
                    try Task.checkCancellation()
                    translated.replaceSubrange(startIndex..<(startIndex + texts.count), with: texts)
                    // 先补上空闲请求槽，再等待界面处理，不让渲染降低网络吞吐。
                    if nextBatch < batches.count {
                        submit(nextBatch)
                        nextBatch += 1
                    }
                    await onBatchComplete(startIndex, texts)
                    try Task.checkCancellation()
                }
                try Task.checkCancellation()
                return translated
            } catch {
                group.cancelAll()
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                throw error
            }
        }
    }

    /// 从模型输出里截出最外层 JSON 对象
    ///
    /// 已经要求了 `response_format: json_object`，但个别兼容端点仍会包一层 ```json 代码块或加一句前言；
    /// 这类包装不是「结构不可用」，没必要因此让整封邮件退回原文。
    private static func jsonObjectData(from raw: String) -> Data {
        if let start = raw.firstIndex(of: "{"),
           let end = raw.lastIndex(of: "}"),
           start < end {
            return Data(raw[start...end].utf8)
        }
        return Data(raw.utf8)
    }
}
