import Foundation

/// 前台流水线保留成功段落，失败只标记对应段落；失败/预览均不能进入成功缓存。
public enum ProgressiveTranslationPipeline {
    public struct Report: Sendable {
        public let texts: [String?]
        public let failedIndices: [Int]
        public let cacheHits: Int
    }
    public struct Batch: Sendable, Equatable {
        public let indices: [Int]
    }
    private struct JobResult: Sendable {
        var texts: [Int: String] = [:]
        var failed: [Int] = []
    }
    private actor PreviewParser {
        private var parser: StreamingBatchJSON
        private var pending: [Int: String] = [:]
        private var publishedAt = Date.distantPast
        init(count: Int) { parser = StreamingBatchJSON(expectedCount: count) }
        func append(_ text: String) throws -> [StreamingBatchJSON.Preview] {
            for preview in try parser.append(text) { pending[preview.index] = preview.text }
            guard Date().timeIntervalSince(publishedAt) >= 0.03 else { return [] }
            publishedAt = Date()
            let result = pending.keys.sorted().map { StreamingBatchJSON.Preview(index: $0, text: pending[$0]!) }
            pending.removeAll(keepingCapacity: true)
            return result
        }
    }

    /// 上下文与分批/邮件 ID 无关，引用段落换邮件仍可复用；邻段变化则重新翻译。
    public static func context(for index: Int, paragraphs: [String]) -> String {
        let neighbors = [index > 0 ? String(paragraphs[index - 1].prefix(1200)) : "",
                         index + 1 < paragraphs.count ? String(paragraphs[index + 1].prefix(1200)) : ""]
        return String(data: try! JSONEncoder().encode(neighbors), encoding: .utf8)!
    }

    /// 首屏最多两段；其他批次同时受段数和字符预算限制。超长单段独立请求、不截断原文。
    public static func plan(indices: [Int], paragraphs: [String], prioritizeFirstScreen: Bool) -> [Batch] {
        var remaining = indices
        var result: [Batch] = []
        if prioritizeFirstScreen && paragraphs.count > BatchTranslation.maxParagraphsPerBatch {
            let first = remaining.filter { $0 < 2 }
            if !first.isEmpty {
                if first.map({ paragraphs[$0].count }).reduce(0, +) > 6000 {
                    result += first.map { Batch(indices: [$0]) }
                } else { result.append(Batch(indices: first)) }
                remaining.removeAll { $0 < 2 }
            }
        }
        var chunk: [Int] = [], size = 0
        for index in remaining {
            let length = paragraphs[index].count
            if !chunk.isEmpty && (chunk.count == BatchTranslation.maxParagraphsPerBatch || size + length > 6000) {
                result.append(Batch(indices: chunk)); chunk = []; size = 0
            }
            chunk.append(index); size += length
        }
        if !chunk.isEmpty { result.append(Batch(indices: chunk)) }
        return result
    }

    public static func translate(
        paragraphs: [String], targetLang: TargetLanguage, config: TranslationConfig, client: LLMClient,
        cache: ParagraphTranslationCache = .shared, force: Bool = false, existing: [String?]? = nil,
        onPreview: @Sendable @escaping (Int, String) async -> Void = { _, _ in },
        onComplete: @Sendable @escaping (Int, String) async -> Void = { _, _ in }
    ) async throws -> Report {
        try Task.checkCancellation()
        let contexts = paragraphs.indices.map { context(for: $0, paragraphs: paragraphs) }
        let keys = paragraphs.indices.map {
            ParagraphTranslationCache.makeKey(original: paragraphs[$0], context: contexts[$0], targetLang: targetLang, config: config)
        }
        var texts = [String?](repeating: nil, count: paragraphs.count)
        var pending: [Int] = [], hits = 0
        for index in paragraphs.indices {
            try Task.checkCancellation()
            if let existing, index < existing.count, let text = existing[index], !text.isEmpty {
                texts[index] = text
            } else if !force && config.useParagraphCache, let text = cache.get(key: keys[index]) {
                texts[index] = text; hits += 1
            } else {
                if force && config.useParagraphCache { cache.remove(key: keys[index]) }
                pending.append(index)
            }
            if let text = texts[index] { await onComplete(index, text) }
        }
        let batches = plan(indices: pending, paragraphs: paragraphs, prioritizeFirstScreen: config.prioritizeFirstScreen)
        let results = try await withThrowingTaskGroup(of: JobResult.self) { group in
            var next = 0, active = 0
            var results: [JobResult] = []
            func submit(_ batch: Batch) {
                group.addTask(priority: batch.indices.first == 0 ? .userInitiated : .medium) {
                    try await execute(batch: batch, paragraphs: paragraphs, contexts: contexts, targetLang: targetLang,
                                      config: config, client: client, cache: cache, keys: keys, maySplit: true, onPreview: onPreview)
                }
            }
            func fill() async {
                let limit = await client.runtime.concurrencyLimit(for: client.providerKey, configured: config.maxConcurrentRequests)
                while next < batches.count && active < limit {
                    submit(batches[next]); next += 1; active += 1
                }
            }
            await fill()
            while let result = try await group.next() {
                try Task.checkCancellation()
                active -= 1
                await fill()
                for index in result.texts.keys.sorted() {
                    try Task.checkCancellation()
                    await onComplete(index, result.texts[index]!)
                }
                results.append(result)
            }
            try Task.checkCancellation()
            return results
        }
        var failed: [Int] = []
        for result in results {
            for (index, text) in result.texts { texts[index] = text }
            failed += result.failed
        }
        try Task.checkCancellation()
        return Report(texts: texts, failedIndices: failed.sorted(), cacheHits: hits)
    }

    private static func execute(
        batch: Batch, paragraphs: [String], contexts: [String], targetLang: TargetLanguage,
        config: TranslationConfig, client: LLMClient, cache: ParagraphTranslationCache,
        keys: [String], maySplit: Bool, onPreview: @Sendable @escaping (Int, String) async -> Void
    ) async throws -> JobResult {
        var lastError: Error = LLMError.emptyContent
        for attempt in 0..<2 {
            try Task.checkCancellation()
            do {
                let parser = PreviewParser(count: batch.indices.count)
                let contextPrompt = batch.indices.enumerated().map { "- 段落\($0.offset)参考上下文：\(contexts[$0.element])" }.joined(separator: "\n")
                let prompt = "【参考上下文：仅供理解，不翻译】\n" + contextPrompt + "\n"
                    + BatchTranslation.prompt(targetLang: targetLang, paragraphs: batch.indices.map { paragraphs[$0] })
                let raw = try await client.chatForTranslation(messages: [ChatMessage(role: "user", content: prompt)], mode: config.streamingMode) { delta in
                    for preview in try await parser.append(delta) {
                        try Task.checkCancellation()
                        await onPreview(batch.indices[preview.index], preview.text)
                    }
                }
                try Task.checkCancellation()
                let data: Data
                if let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end { data = Data(raw[start...end].utf8) }
                else { data = Data(raw.utf8) }
                let response: BatchTranslationResponse
                do { response = try JSONDecoder().decode(BatchTranslationResponse.self, from: data) }
                catch { throw BatchTranslationError.invalidResponseJSON("响应结构不可用") }
                let aligned = try BatchTranslation.alignedTexts(response, expectedCount: batch.indices.count)
                var result = JobResult()
                for (offset, index) in batch.indices.enumerated() {
                    try Task.checkCancellation()
                    result.texts[index] = aligned[offset]
                    if config.useParagraphCache { cache.set(key: keys[index], text: aligned[offset]) }
                }
                return result
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                lastError = error
                if isStructural(error) && maySplit && batch.indices.count > 1 { break }
                guard attempt == 0 && isRetryable(error) else { break }
                // 不在 UI 上人为等待；这里仅为真实错误退避，Retry-After 由客户端统一许可执行。
                if await client.runtime.cooldownRemaining(for: client.providerKey) > 60 { break }
                if error as? LLMError != .badStatus(429) { try await Task.sleep(nanoseconds: 150_000_000) }
            }
        }
        if maySplit && isStructural(lastError) && batch.indices.count > 1 {
            let middle = (batch.indices.count + 1) / 2
            var result = JobResult()
            for indices in [Array(batch.indices[..<middle]), Array(batch.indices[middle...])] {
                let child = try await execute(batch: Batch(indices: indices), paragraphs: paragraphs, contexts: contexts,
                                              targetLang: targetLang, config: config, client: client, cache: cache, keys: keys,
                                              maySplit: false, onPreview: onPreview)
                result.texts.merge(child.texts) { _, new in new }
                result.failed += child.failed
            }
            return result
        }
        return JobResult(failed: batch.indices)
    }

    private static func isStructural(_ error: Error) -> Bool {
        error is BatchTranslationError || [LLMError.emptyContent, .invalidStream, .incompleteStream].contains(error as? LLMError ?? .streamingUnavailable)
    }
    private static func isRetryable(_ error: Error) -> Bool {
        if isStructural(error) { return true }
        if case LLMError.badStatus(let code) = error { return [429, 500, 502, 503, 504].contains(code) }
        if let error = error as? URLError { return [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) }
        return false
    }
}
