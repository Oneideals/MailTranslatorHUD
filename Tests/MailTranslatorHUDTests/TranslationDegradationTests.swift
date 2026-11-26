import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死「整封降级回原文」这件事必须被当成**一种结果**，而不是一次成功。
///
/// 批量通道任一批失败时，整封邮件的 `translated` 会被写成 `original`（半译半原文会让双语对照错位，
/// 这条降级是批准的）。问题在于降级之后什么都不说：
/// - 界面读数写着「全部 N 段翻译就绪 (100%)」；
/// - 这份「译文」与原文逐字节相同，却被写进 `MailCacheService`；
/// 于是用户重开这封邮件就是 0ms 缓存命中 —— 翻译永远不会再发生，也没有任何东西提示他重试。
///
/// 这里锁住两条不变量：
/// 1. 失败必须通过 `onOutcome` 报成 `.degradedToOriginal`，并且**早于**任何逐段回调
///    （HUD 就是在逐段回调里写缓存的，晚一步就是「失败已落盘」）；
/// 2. 服务侧不得把降级结果写进缓存。
///
/// 测试不访问真实网络：`apiEndpoint` 填一个非法串，`LLMClient.chatCompletionsURL` 返回 nil 并抛
/// `URLError(.badURL)`。这不是「网络失败」，而是「批处理抛错」的最小复现，与真实 401 / 429 / 超时
/// 走同一条 `catch` 分支 —— 判据是「有没有抛错」，与具体错误类型无关。
final class TranslationDegradationTests: XCTestCase {

    private let targetLang: TargetLanguage = .zhHans

    // MARK: - 夹具

    /// 非法 endpoint：请求在发出去之前就失败，零网络、零超时、完全确定性
    private func makeFailingConfig() -> TranslationConfig {
        TranslationConfig(
            provider: .deepseek,
            apiEndpoint: "这不是一个合法的 endpoint",
            apiKey: "sk-test",
            modelName: "deepseek-chat"
        )
    }

    /// 演示模式：永远成功，用来做「正常翻译」的负控
    private func makeMockConfig() -> TranslationConfig {
        TranslationConfig(
            provider: .mock,
            apiEndpoint: "",
            apiKey: "",
            modelName: TranslationProvider.mock.defaultModel
        )
    }

    /// 每封测试邮件用独立 id 与正文，缓存键唯一：既不会命中既有缓存，也便于测试后精确删除自己那条
    private func makeMessage(paragraphs: [String] = ["Hello team, please review.", "Thanks a lot for the help."]) -> EmailMessage {
        let nonce = UUID().uuidString
        return EmailMessage(
            id: "degradation-test-\(nonce)",
            subject: "Q3 numbers",
            sender: "alice@example.com",
            date: "2026-01-01",
            rawContent: paragraphs.joined(separator: "\n\n") + "\n\n\(nonce)",
            paragraphs: paragraphs.map { EmailParagraph(original: $0) },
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

    /// 回调顺序日志：降级提示与逐段回调谁先谁后，是这条修复的核心，必须能看出顺序
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []

        func record(_ event: String) {
            lock.lock()
            defer { lock.unlock() }
            events.append(event)
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    // MARK: - 1. 失败：报出降级，且不落缓存

    func testFailedBatchReportsDegradedOutcomeAndSkipsCacheWrite() async throws {
        let config = makeFailingConfig()
        let message = makeMessage()
        let key = cacheKey(for: message, config: config)
        MailCacheService.shared.delete(key: key)
        defer { MailCacheService.shared.delete(key: key) }

        let events = EventLog()
        let result = try await TranslationService.shared.translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphChunk: { _, _ in },
            onParagraphComplete: { index, _ in events.record("complete:\(index)") },
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in },
            onOutcome: { outcome in events.record(outcome.isDegraded ? "outcome:degraded" : "outcome:translated") }
        )

        // 降级本身是批准的行为：整封回退原文，且每段都要停止 loading（否则 UI 永远转圈）
        XCTAssertEqual(
            result.paragraphs.map { $0.translated ?? "<nil>" },
            message.paragraphs.map { $0.original },
            "真正的批量失败必须整封回退原文（回退粒度是整封，不是半译半原文）"
        )
        XCTAssertEqual(result.paragraphs.map { $0.isLoading }, [false, false], "回退后每段都应停止 loading")

        // ① 必须报出「整封降级」，而且早于任何逐段回调
        XCTAssertEqual(
            events.all.first,
            "outcome:degraded",
            "降级必须先于逐段回调报出去：HUD 的缓存写入就发生在 onParagraphComplete 里，"
                + "晚一步就是「一次失败已经被当成成功落盘」。实际事件序列 = \(events.all)"
        )
        XCTAssertTrue(
            events.all.contains("complete:0"),
            "降级之后仍要正常回放（用户至少能看到原文）：实际事件序列 = \(events.all)"
        )

        // ② 服务侧不得落缓存
        //    L2 是异步写的：先等一拍再断言，否则「还没写完」会被误判成「没写」
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(
            MailCacheService.shared.get(key: key),
            "失败批次的「译文」与原文逐字节相同：写进缓存，用户重开这封邮件就是 0ms 命中，翻译永远不会再发生"
        )
    }

    // MARK: - 2. 负控：正常翻译照旧落缓存、且不报降级

    func testSuccessfulTranslationWritesCacheAndReportsNoDegradation() async throws {
        let config = makeMockConfig()
        let message = makeMessage(paragraphs: ["Short one.", "Short two."])
        let key = cacheKey(for: message, config: config)
        MailCacheService.shared.delete(key: key)
        defer { MailCacheService.shared.delete(key: key) }

        let events = EventLog()
        let result = try await TranslationService.shared.translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphChunk: { _, _ in },
            onParagraphComplete: { _, _ in },
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in },
            onOutcome: { outcome in events.record(outcome.isDegraded ? "outcome:degraded" : "outcome:translated") }
        )

        XCTAssertEqual(
            result.paragraphs.map { $0.translated ?? "<nil>" },
            ["[译文 - 简体中文] Short one.", "[译文 - 简体中文] Short two."],
            "正常翻译必须真的产出译文"
        )
        XCTAssertEqual(events.all, [], "正常翻译不得报降级（报多了等于天天狼来了）")

        // 拒绝在缓存目录里留残留：`set` 的 L2 写入是异步的，先等一拍
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNotNil(
            MailCacheService.shared.get(key: key),
            "正常译文必须落缓存，否则「切走邮件再切回来 0ms 秒开」这条体验就没了"
        )
    }

    // MARK: - 3. 结局与槽位的契约（HUD 的缓存写入读的就是它）

    func testSlotRemembersDegradedOutcomeForCacheWriters() {
        let slot = EffectiveEngineSlot(
            providerFingerprint: TranslationFingerprint(provider: .deepseek, model: "deepseek-chat")
        )

        XCTAssertFalse(slot.isDegraded, "还没开始翻译时不能算降级")

        slot.publishOutcome(.degradedToOriginal(notice: TranslationOutcome.degradedToOriginalNotice))
        XCTAssertTrue(
            slot.isDegraded,
            "降级必须留在槽位里：HUD 的每一次缓存写入都要问它（`writeCache` 的 guard）"
        )

        slot.publishOutcome(.translated)
        XCTAssertFalse(slot.isDegraded, "重新翻译成功后必须回到「有译文」")
    }

    func testDegradedNoticePointsAtRetry() throws {
        XCTAssertNil(TranslationOutcome.translated.notice, "正常结局没有提示语")

        let notice = try XCTUnwrap(
            TranslationOutcome.degradedToOriginal(notice: TranslationOutcome.degradedToOriginalNotice).notice
        )
        XCTAssertTrue(
            notice.contains("重新翻译"),
            "降级提示必须把重试入口指出来（此刻唯一有用的动作就是重试），实际 = \(notice)"
        )
        XCTAssertTrue(
            notice.contains("原文"),
            "降级提示必须说清「现在看到的是原文」，实际 = \(notice)"
        )
    }
}
