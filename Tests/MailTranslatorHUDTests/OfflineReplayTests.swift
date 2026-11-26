import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死「离线回放通道也走打字机封顶 + 可取消」。
///
/// 系统翻译通道与大模型通道早就改成按块回放了（`TypewriterPlan`，单段最多 150 块 ≈ 1.5 秒），
/// 但 `.mock` 与 `.agyCLI` 两条离线通道还停在「逐字 sleep」：12ms / 10ms 一个字，
/// 一段 3000 字的正文要打 30~36 秒，整封长邮件能把浮窗拖住几分钟。
///
/// 这不是边角场景：`.mock` 现在是「选了系统翻译但没装语言包 / 没配 Key」的落点，
/// 也就是**最容易撞上**的一条路。而且两条通道的 `try? await Task.sleep` 把取消错误吞掉了 ——
/// 用户切走邮件后回放还在继续，末尾还把结果写进缓存。
///
/// 覆盖方式：跑真的 mock 翻译，量两件事 —— 回放总时长被 `TypewriterPlan` 的块数封住、
/// 回放中途取消会抛 `CancellationError` 且不落缓存。AGy 通道与 mock 共用同一个
/// `TranslationService.replayTypewriter`（AGy 需要本机装 CLI，本机跑不起来，只能靠代码结构 +
/// 类型检查保证），所以这里用 mock 这条能真跑的等价路径钉住那份共用实现。
final class OfflineReplayTests: XCTestCase {

    private let targetLang: TargetLanguage = .zhHans
    private let mockPrefix = "[译文 - 简体中文] "

    private func makeMockConfig() -> TranslationConfig {
        TranslationConfig(
            provider: .mock,
            apiEndpoint: "",
            apiKey: "",
            modelName: TranslationProvider.mock.defaultModel
        )
    }

    private func makeMessage(_ text: String) -> EmailMessage {
        let nonce = UUID().uuidString
        return EmailMessage(
            id: "replay-test-\(nonce)",
            subject: "Long thread",
            sender: "carol@example.com",
            date: "2026-03-03",
            rawContent: "\(text)\n\n\(nonce)",
            paragraphs: [EmailParagraph(original: text)],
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

    private final class ChunkLog: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [String] = []

        func record(_ chunk: String) {
            lock.lock()
            defer { lock.unlock() }
            chunks.append(chunk)
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return chunks
        }
    }

    // MARK: - 1. 3000 字的段落必须在封顶时长内回放完

    func testMockReplayIsCappedByTypewriterPlan() async throws {
        let config = makeMockConfig()
        let longText = String(repeating: "译", count: 3000)
        let message = makeMessage(longText)
        let key = cacheKey(for: message, config: config)
        MailCacheService.shared.delete(key: key)
        defer { MailCacheService.shared.delete(key: key) }

        let chunks = ChunkLog()
        let startedAt = Date()
        let result = try await TranslationService.shared.translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            force: true,
            onParagraphChunk: { _, chunk in chunks.record(chunk) },
            onParagraphComplete: { _, _ in },
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in }
        )
        let elapsed = Date().timeIntervalSince(startedAt)

        // 回放本身要无损：切块只是把「逐字」变成「每块多字」，一个字都不能丢
        let fullText = mockPrefix + longText
        XCTAssertEqual(result.paragraphs.first?.translated, fullText, "回放结果必须与译文逐字符一致")

        let expectedChunkCount = TypewriterPlan.make(characterCount: fullText.count).chunks(of: fullText).count
        XCTAssertEqual(
            chunks.all.count,
            expectedChunkCount,
            "mock 通道必须按 `TypewriterPlan` 的块切分回调（逐字回调 = 3000 多次，按块 = \(expectedChunkCount) 次）"
        )
        XCTAssertEqual(chunks.all.joined(), fullText, "按块回调拼回去必须与译文逐字符相同")
        XCTAssertLessThanOrEqual(
            chunks.all.count,
            TypewriterPlan.maxChunkCount + 1,
            "单段回调次数必须被 `TypewriterPlan.maxChunkCount` 封住（长段落不能退化成逐字）"
        )

        // 3000 字逐字 12ms = 36 秒；按块封顶后约 1.5 秒。给足余量也不该接近上限。
        XCTAssertLessThan(
            elapsed,
            10.0,
            "mock 回放必须走封顶的 `TypewriterPlan` 节奏：逐字 12ms 时这一段要 36 秒，实际耗时 \(elapsed) 秒"
        )
    }

    // MARK: - 2. 回放中途取消：必须上抛，且不落缓存

    func testCancelledMockReplayThrowsAndSkipsCacheWrite() async throws {
        let config = makeMockConfig()
        let longText = String(repeating: "译", count: 3000)
        let message = makeMessage(longText)
        let key = cacheKey(for: message, config: config)
        MailCacheService.shared.delete(key: key)
        defer { MailCacheService.shared.delete(key: key) }

        let task = Task { () -> EmailMessage in
            try await TranslationService.shared.translateEmailSegmentStreaming(
                message: message,
                targetLang: targetLang,
                config: config,
                force: true,
                onParagraphChunk: { _, _ in },
                onParagraphComplete: { _, _ in },
                onProgressUpdate: { _, _ in },
                onSummaryUpdate: { _, _, _ in }
            )
        }

        // 回放本身约 1.5 秒；80ms 后取消必然落在回放途中（原实现会继续打完并把结果写进缓存）
        try await Task.sleep(nanoseconds: 80_000_000)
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

        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(
            MailCacheService.shared.get(key: key),
            "被取消的回放不得写缓存：用户切走邮件后重开，会 0ms 命中这份半截结果，翻译永远不会再发生"
        )
    }
}
