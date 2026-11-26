import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死「重新翻译」这个点击真的会重新翻译。
///
/// 原来的实现只删 provider 指纹那一格（`HUDViewModel.retranslateCurrentMail`），而译文根本不在那一格：
/// 系统翻译失败后的回退译文存在「实际引擎 / 回退标记」那一格（见 `TranslationService.fingerprint`）。
/// 于是典型的失败序列是：
///
/// 1. 系统翻译失败 → 回退译文写进回退标记那一格；
/// 2. 用户点「重新翻译」→ 删的是 apple 那一格（本来就空的）；
/// 3. 系统翻译再失败一次（再花一轮请求）→ 旧回退译文被**瞬间重放**；
///
/// 用户看到的是「点了没反应」。同类问题还有端点 / Key 变更：它们不在指纹里，只删键根本换不掉结果。
/// 修复是给 `translateEmailSegmentStreaming` 加 `force`：三处缓存读全部让开（前置拦截、实际引擎那格、
/// 回退那格），把「用户明确要求重翻」这件事变成一条不会被缓存悄悄吃掉的路径。
final class TranslationForceRefreshTests: XCTestCase {

    private let targetLang: TargetLanguage = .zhHans
    private let sentinelText = "SENTINEL（旧译文）"

    // MARK: - 夹具

    /// 每封测试邮件用独立 id 与正文，缓存键唯一
    private func makeMessage(_ text: String = "Only one paragraph.") -> EmailMessage {
        let nonce = UUID().uuidString
        return EmailMessage(
            id: "force-test-\(nonce)",
            subject: "Re: contract draft",
            sender: "bob@example.com",
            date: "2026-02-02",
            rawContent: "\(text)\n\n\(nonce)",
            paragraphs: [EmailParagraph(original: text)],
            isSummaryLoading: true
        )
    }

    /// 塞进缓存的那份「旧译文」：只要它出现在结果里，就说明这次点击被缓存吃掉了
    private func makeSentinel(for message: EmailMessage) -> EmailMessage {
        var sentinel = message
        sentinel.paragraphs = message.paragraphs.map {
            EmailParagraph(original: $0.original, translated: sentinelText, isLoading: false)
        }
        sentinel.summary = "SENTINEL 摘要"
        sentinel.isSummaryLoading = false
        return sentinel
    }

    private func key(for message: EmailMessage, fingerprint: TranslationFingerprint) -> String {
        MailCacheService.makeCacheKey(
            mailId: message.id,
            content: message.rawContent,
            targetLang: targetLang,
            fingerprint: fingerprint
        )
    }

    private func translate(
        message: EmailMessage,
        config: TranslationConfig,
        force: Bool
    ) async throws -> EmailMessage {
        try await TranslationService.shared.translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            force: force,
            onParagraphChunk: { _, _ in },
            onParagraphComplete: { _, _ in },
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in }
        )
    }

    // MARK: - 1. 前置拦截（provider 指纹那一格）

    func testForceBypassesProviderCacheInterception() async throws {
        let config = TranslationConfig(
            provider: .mock,
            apiEndpoint: "",
            apiKey: "",
            modelName: TranslationProvider.mock.defaultModel
        )
        let message = makeMessage()
        let cacheKey = key(for: message, fingerprint: TranslationFingerprint(config: config))
        MailCacheService.shared.delete(key: cacheKey)
        defer { MailCacheService.shared.delete(key: cacheKey) }

        MailCacheService.shared.set(key: cacheKey, message: makeSentinel(for: message), targetLang: targetLang)

        // 不强制：前置拦截把这封邮件的旧译文直接放回来 —— 这就是「切回邮件 0ms 秒开」
        let replayed = try await translate(message: message, config: config, force: false)
        XCTAssertEqual(
            replayed.paragraphs.first?.translated,
            sentinelText,
            "不强制时必须照旧命中前置拦截（否则「切走再切回 0ms 秒开」这条体验就没了）"
        )

        // 强制：跳过前置拦截，真的重新跑一遍引擎
        let retranslated = try await translate(message: message, config: config, force: true)
        XCTAssertEqual(
            retranslated.paragraphs.first?.translated,
            "[译文 - 简体中文] Only one paragraph.",
            "force 必须跳过前置缓存拦截，实际拿到 = \(retranslated.paragraphs.first?.translated ?? "<nil>")"
        )
    }

    // MARK: - 2. 实际引擎那一格（provider 与实际引擎不一致时）

    func testForceBypassesEffectiveEngineReplay() async throws {
        // 选了大模型但没填 Key → 实际引擎是演示模式；旧译文存在演示模式那一格，
        // 与 provider 指纹那一格**不是同一个键**（这正是旧实现删不干净的原因）
        let config = TranslationConfig(
            provider: .deepseek,
            apiEndpoint: TranslationProvider.deepseek.defaultBaseURL,
            apiKey: "",
            modelName: "deepseek-chat"
        )
        let message = makeMessage()
        let providerKey = key(for: message, fingerprint: TranslationFingerprint(config: config))
        let effectiveKey = key(for: message, fingerprint: TranslationService.fingerprint(for: .mock, config: config))
        MailCacheService.shared.delete(key: providerKey)
        MailCacheService.shared.delete(key: effectiveKey)
        defer {
            MailCacheService.shared.delete(key: providerKey)
            MailCacheService.shared.delete(key: effectiveKey)
        }

        MailCacheService.shared.set(key: effectiveKey, message: makeSentinel(for: message), targetLang: targetLang)

        let replayed = try await translate(message: message, config: config, force: false)
        XCTAssertEqual(
            replayed.paragraphs.first?.translated,
            sentinelText,
            "不强制时「实际引擎」那一格必须照旧重放（演示模式不该每次触发都重新打字机回放一遍）"
        )

        let forced = try await translate(message: message, config: config, force: true)
        XCTAssertEqual(
            forced.paragraphs.first?.translated,
            "[译文 - 简体中文] Only one paragraph.",
            "force 必须连「实际引擎」那一格也跳过，实际拿到 = \(forced.paragraphs.first?.translated ?? "<nil>")"
        )
    }

    // MARK: - 3. 回退那一格（I2 的原始复现序列）

    /// 系统翻译失败 → 回退译文落在回退标记那一格 → 用户点「重新翻译」→
    /// 旧实现只删 provider 那一格（里面本来就是空的）→ 系统翻译再失败 → 回退那一格被瞬间重放。
    func testForceInvalidatesAppleFallbackSlot() async throws {
        let config = TranslationConfig(
            provider: .appleSystem,
            apiEndpoint: TranslationProvider.appleSystem.defaultBaseURL,
            apiKey: "sk-test",
            modelName: TranslationProvider.appleSystem.defaultModel,
            llmFallback: LLMFallbackProfile(
                provider: .deepseek,
                endpoint: "这不是一个合法的 endpoint",
                model: "deepseek-chat"
            )
        )
        let message = makeMessage()

        // 回退那条路的指纹由 `fingerprint(for:engine:config:)` 单点给出（公开，与生产同一条计算）
        let providerFingerprint = TranslationFingerprint(config: config)
        let fallbackFingerprint = TranslationService.fingerprint(for: .llm, config: config)
        XCTAssertNotEqual(
            fallbackFingerprint,
            providerFingerprint,
            "回退译文与系统翻译不能共用一格：共用的话，装好语言包后也只会一直读到回退那份"
        )

        let providerKey = key(for: message, fingerprint: providerFingerprint)
        let fallbackKey = key(for: message, fingerprint: fallbackFingerprint)
        MailCacheService.shared.delete(key: providerKey)
        MailCacheService.shared.delete(key: fallbackKey)
        defer {
            MailCacheService.shared.delete(key: providerKey)
            MailCacheService.shared.delete(key: fallbackKey)
        }
        MailCacheService.shared.set(key: fallbackKey, message: makeSentinel(for: message), targetLang: targetLang)

        // 目标语言没变：这次不是「用户改了语言」，就是正经的系统翻译失败 → 照旧回退
        UserDefaults.standard.set(targetLang.rawValue, forKey: AppSettings.targetLanguageDefaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: AppSettings.targetLanguageDefaultsKey) }

        let replayed = try await translate(message: message, config: config, force: false)
        XCTAssertEqual(
            replayed.paragraphs.first?.translated,
            sentinelText,
            "不强制时回退那一格照旧重放（这是「系统翻译不可用也能秒开」的来路）"
        )

        let forced = try await translate(message: message, config: config, force: true)
        XCTAssertNotEqual(
            forced.paragraphs.first?.translated,
            sentinelText,
            "force 必须连回退那一格也不重放，否则「重新翻译」就是一次看起来没反应的点击"
        )
        XCTAssertEqual(
            forced.paragraphs.first?.translated,
            forced.paragraphs.first?.original,
            "回退那条路本身仍然发不出去（端点非法）：整封降级回原文是正确的，但它必须是一次真的尝试"
        )
    }
}
