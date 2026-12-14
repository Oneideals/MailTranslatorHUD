import Foundation

/// 可选、低优先级的相邻邮件预翻译。前台切换立即取消；没有独立 UI 写入通道。
@MainActor
public final class MailPrefetchController {
    public typealias Neighbors = (String, Int) async throws -> [EmailMessage]
    private let service: TranslationService
    private let neighbors: Neighbors
    private let defaults: UserDefaults
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private static let dayKey = "MailTranslatorHUD.prefetchBudgetDay"
    private static let countKey = "MailTranslatorHUD.prefetchBudgetCount"

    public init(service: TranslationService = .shared, defaults: UserDefaults = .standard,
                neighbors: @escaping Neighbors = { id, limit in
                    try await Task.detached(priority: .utility) {
                        try MailScriptService.shared.fetchNearbyMail(after: id, limit: limit)
                    }.value
                }) {
        self.service = service
        self.defaults = defaults
        self.neighbors = neighbors
    }
    public func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
    }
    public func schedule(after selectedID: String, enabled: Bool, targetLang: TargetLanguage,
                         config: TranslationConfig, dailyLimit: Int) {
        stop()
        guard enabled, config.provider.requiresAPIKey,
              !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let token = generation
        let limit = min(50, max(1, dailyLimit))
        let backgroundConfig = TranslationConfig(provider: config.provider, apiEndpoint: config.apiEndpoint,
            apiKey: config.apiKey, modelName: config.modelName, agyPath: config.agyPath,
            llmFallback: config.llmFallback, maxConcurrentRequests: 1, streamingMode: config.streamingMode,
            prioritizeFirstScreen: false, useParagraphCache: config.useParagraphCache)
        task = Task(priority: .background) { [weak self] in
            guard let self else { return }
            defer { if self.generation == token { self.task = nil } }
            do {
                // 仅对后台做短暂闲置防抖，快速浏览时不发送不必要的预翻译请求。
                try await Task.sleep(nanoseconds: 350_000_000)
                try Task.checkCancellation()
                guard self.generation == token, self.remaining(limit: limit) > 0 else { return }
                let candidates = try await self.neighbors(selectedID, min(2, self.remaining(limit: limit)))
                try Task.checkCancellation()
                guard self.generation == token else { return }
                var visited = Set<String>()
                for var message in candidates.prefix(2) {
                    try Task.checkCancellation()
                    guard self.generation == token else { return }
                    guard message.id != selectedID, visited.insert(message.id).inserted,
                          !message.rawContent.isEmpty, message.rawContent.count <= 20_000 else { continue }
                    if targetLang == .zhHans && TranslationService.isChineseText(message.rawContent) { continue }
                    let key = MailCacheService.makeCacheKey(mailId: message.id, content: message.rawContent,
                        targetLang: targetLang, fingerprint: TranslationFingerprint(config: backgroundConfig))
                    if MailCacheService.shared.get(key: key) != nil { continue }
                    guard self.reserve(limit: limit) else { return }
                    message.paragraphs = self.service.splitIntoParagraphs(text: message.rawContent)
                    _ = try await self.service.translateEmailSegmentStreaming(
                        message: message, targetLang: targetLang, config: backgroundConfig,
                        onParagraphChunk: { _, _ in }, onParagraphComplete: { _, _ in },
                        onProgressUpdate: { _, _ in }, onSummaryUpdate: { _, _, _ in }
                    )
                }
            } catch {
                // 背景失败不影响前台，也不进行无限重试；本次预算已消耗。
            }
        }
    }
    private func remaining(limit: Int) -> Int {
        let today = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        if defaults.double(forKey: Self.dayKey) != today {
            defaults.set(today, forKey: Self.dayKey)
            defaults.set(0, forKey: Self.countKey)
        }
        return max(0, limit - max(0, defaults.integer(forKey: Self.countKey)))
    }
    private func reserve(limit: Int) -> Bool {
        guard remaining(limit: limit) > 0 else { return false }
        defaults.set(max(0, defaults.integer(forKey: Self.countKey)) + 1, forKey: Self.countKey)
        return true
    }
}
