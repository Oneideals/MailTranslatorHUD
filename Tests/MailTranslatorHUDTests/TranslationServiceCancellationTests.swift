import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死「用户切走邮件」与「批量失败」之间的边界。
///
/// 段落批量通道在 `executeAPISegmentStreaming` 的 `catch` 里做「整封回退原文」是被批准的降级，
/// 但 `catch` 会连 `URLError(.cancelled)`（宿主取消任务时 `URLSession` 抛出的东西）一起抓到。
/// 视图确实会取消：`HUDContentView` 切换邮件 / 重译时调用 `currentTranslationTask?.cancel()`。
/// 于是取消变成了「每段译文 = 原文」，而这条消息随后被写进 `MailCacheService`，
/// 用户重开这封邮件就是 0ms 缓存命中 —— 翻译静默地永远不再发生。
///
/// 这里锁住两条不变量：
/// 1. 任务被取消时 `translateEmailSegmentStreaming` 必须抛 `CancellationError`，
///    不得返回一封「译文逐字等于原文」的消息（回退只留给真正的批量失败）；
/// 2. 被取消的翻译不得在 `MailCacheService` 里留下任何条目（否则下次直接命中）。
///
/// 测试不访问真实网络：`apiEndpoint` 填一个非法串，`LLMClient.chatCompletionsURL` 返回 nil 并抛
/// `URLError(.badURL)`。这不是「网络失败」，而是「`catch` 抓到非 `CancellationError` 的错误」的
/// 最小复现，与真实场景走同一条分支 —— 判据是 `Task.isCancelled`，与具体错误类型无关。
final class TranslationServiceCancellationTests: XCTestCase {

    private let targetLang: TargetLanguage = .zhHans

    // MARK: - 夹具

    /// 非法 endpoint：请求在发出去之前就失败，零网络、零超时、完全确定性
    private func makeConfig() -> TranslationConfig {
        TranslationConfig(
            provider: .deepseek,
            apiEndpoint: "这不是一个合法的 endpoint",
            apiKey: "test-key",
            modelName: "deepseek-chat"
        )
    }

    /// 每封测试邮件用独立 id 与正文，缓存键唯一：既不会命中既有缓存，也便于测试后精确删除自己那条
    private func makeMessage() -> EmailMessage {
        let nonce = UUID().uuidString
        return EmailMessage(
            id: "cancel-test-\(nonce)",
            subject: "Q3 numbers",
            sender: "alice@example.com",
            date: "2026-01-01",
            rawContent: "Hello team, please review.\n\nThanks a lot for the help.\n\n\(nonce)",
            paragraphs: [
                EmailParagraph(original: "Hello team, please review."),
                EmailParagraph(original: "Thanks a lot for the help.")
            ],
            isSummaryLoading: true
        )
    }

    private func cacheKey(for message: EmailMessage, config: TranslationConfig) -> String {
        MailCacheService.makeCacheKey(
            mailId: message.id,
            content: message.rawContent,
            targetLang: targetLang,
            fingerprint: TranslationFingerprint(config: config)
        )
    }

    /// 记录 `onParagraphComplete` 回调到的文本。
    /// 回调是 `@Sendable` 闭包，且视图在回调里就写缓存（`HUDContentView` 的 `MailCacheService.shared.set`），
    /// 所以这里必须能看出「取消后还逐段回调了原文」——那是应用层真正的缓存污染入口。
    private final class CompletedLog: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []

        func record(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            texts.append(text)
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return texts
        }
    }

    private func startTranslation(
        of message: EmailMessage,
        config: TranslationConfig,
        completedLog: CompletedLog? = nil
    ) -> Task<EmailMessage, Error> {
        Task { () -> EmailMessage in
            try await TranslationService.shared.translateEmailSegmentStreaming(
                message: message,
                targetLang: targetLang,
                config: config,
                onParagraphChunk: { _, _ in },
                onParagraphComplete: { _, text in completedLog?.record(text) },
                onProgressUpdate: { _, _ in },
                onSummaryUpdate: { _, _, _ in }
            )
        }
    }

    // MARK: - 取消必须上抛，不得回退原文

    /// 取消落在批量请求途中（真实场景：批次还没回来时用户切走邮件）。
    func testCancelledTranslationThrowsInsteadOfFallingBackToOriginal() async throws {
        let config = makeConfig()
        let message = makeMessage()
        let key = cacheKey(for: message, config: config)
        defer { MailCacheService.shared.delete(key: key) }

        let completedLog = CompletedLog()
        let task = startTranslation(of: message, config: config, completedLog: completedLog)
        // 在任务体真正开始执行之前置上取消位：此后 `Task.isCancelled` 在整个函数体内恒为 true
        task.cancel()

        do {
            let result = try await task.value
            XCTFail("取消后没有上抛，而是返回了一封消息：译文 = \(result.paragraphs.map { $0.translated ?? "<nil>" })")
        } catch {
            XCTAssertTrue(
                error is CancellationError,
                "取消应抛 CancellationError，实际抛出 \(type(of: error)): \(error)"
            )
        }

        XCTAssertEqual(
            completedLog.all,
            [],
            "取消后不得逐段回调：视图的 onParagraphComplete 会把回调到的文本直接写进 MailCacheService，"
                + "一旦回调的是回退后的原文，重开邮件就是缓存命中，翻译永远不会再发生"
        )

        XCTAssertNil(
            MailCacheService.shared.get(key: key),
            "被取消的翻译不得写缓存：写入后重开这封邮件就是缓存命中，翻译永远不会再发生"
        )
    }

    /// 取消落在「批量阶段已结束、正在逐段出字」途中：
    /// 此时 `translatedTexts` 可能已经是回退的原文，继续走到缓存写入就会把原文持久化成「已翻译」。
    func testCancelledTranslationDoesNotPersistFallbackOriginals() async throws {
        let config = makeConfig()
        let message = makeMessage()
        let key = cacheKey(for: message, config: config)
        defer { MailCacheService.shared.delete(key: key) }

        // 极速路径没有打字等待：不能再用「30ms 后仍在出字」作为前提。
        // 首段回调里取消当前父任务，确定性覆盖「已展示一段、尚未落整封缓存」。
        let task = Task {
            try await TranslationService.shared.translateEmailSegmentStreaming(
                message: message,
                targetLang: targetLang,
                config: config,
                onParagraphChunk: { _, _ in },
                onParagraphComplete: { index, _ in
                    if index == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                },
                onProgressUpdate: { _, _ in },
                onSummaryUpdate: { _, _, _ in }
            )
        }

        do {
            let result = try await task.value
            XCTFail("取消后没有上抛，而是返回了一封消息：译文 = \(result.paragraphs.map { $0.translated ?? "<nil>" })")
        } catch {
            XCTAssertTrue(
                error is CancellationError,
                "取消应抛 CancellationError，实际抛出 \(type(of: error)): \(error)"
            )
        }

        XCTAssertNil(
            MailCacheService.shared.get(key: key),
            "被取消的翻译不得把回退后的原文写进缓存"
        )
    }

    // MARK: - 真正的批量失败仍然整封回退原文（已批准的降级裁定，防止修取消时把它一起改掉）

    /// 未被取消的批量失败 → 每段译文回退为原文、`isLoading` 置 false。
    ///
    /// 这条降级本身仍然批准（半译半原文会让双语对照错位），但这**不是**一次成功：
    /// 自修复轮 3 起它既不落缓存、也必须通过 `onOutcome` 报出降级，
    /// 那两条由 `TranslationDegradationTests` 钉住；这里只守「回退粒度是整封」。
    func testUncancelledBatchFailureStillFallsBackToOriginal() async throws {
        let config = makeConfig()
        let message = makeMessage()
        let key = cacheKey(for: message, config: config)
        defer { MailCacheService.shared.delete(key: key) }

        let result = try await TranslationService.shared.translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphChunk: { _, _ in },
            onParagraphComplete: { _, _ in },
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in }
        )

        XCTAssertEqual(
            result.paragraphs.map { $0.translated ?? "<nil>" },
            message.paragraphs.map { $0.original },
            "真正的批量失败必须整封回退原文（回退粒度是整封，不是半译半原文）"
        )
        XCTAssertEqual(
            result.paragraphs.map { $0.isLoading },
            [false, false],
            "回退后每段都应停止 loading，否则 UI 会永远转圈"
        )

        // 降级结果本来就不该进缓存（`TranslationDegradationTests` 钉住这一点）；
        // 这里仍然删一次，避免测试之间互相污染（L2 写入是异步的，先等一拍）
        try? await Task.sleep(nanoseconds: 100_000_000)
        MailCacheService.shared.delete(key: key)
    }
}
