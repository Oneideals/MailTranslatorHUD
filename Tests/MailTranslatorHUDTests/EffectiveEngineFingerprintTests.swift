import XCTest
import MailTranslatorHUD

/// 钉死「缓存键必须由**实际产出译文的引擎**决定」这条不变量：
/// `TranslationService.fingerprint(for:config:)`、`EffectiveEngineSlot`、
/// `TranslationService.requestConfig(for:from:)` 与 `TranslationService.engineNotice(...)`。
///
/// 为什么值得单独测：这四个东西一旦错都是静默故障，界面照样显示「全部 N 段翻译就绪 (100%)」：
/// - 回退指纹不换槽 → 一次失败的系统翻译会把未翻译的原文锁进系统翻译的缓存格，
///   用户装好语言包后前端缓存拦截会**永远**命中那份原文，系统翻译再也不会被尝试；
/// - 回退请求配置不换 → 系统翻译的 profile 里没有 HTTP 端点，请求必然 `URLError(.badURL)`，
///   整封邮件静默退化成原文并以「翻译完成」落缓存；
/// - 实际引擎不外露 → 用户选了离线翻译，却在不知情的情况下被计费。
final class EffectiveEngineFingerprintTests: XCTestCase {

    /// 用户选中「Apple 系统翻译」时设置里那一套：端点按定义是空串
    private var appleConfig: TranslationConfig {
        TranslationConfig(
            provider: .appleSystem,
            apiEndpoint: TranslationProvider.appleSystem.defaultBaseURL,
            apiKey: "sk-test",
            modelName: TranslationProvider.appleSystem.defaultModel,
            llmFallback: LLMFallbackProfile(
                provider: .deepseek,
                endpoint: TranslationProvider.deepseek.defaultBaseURL,
                model: "deepseek-chat"
            )
        )
    }

    // MARK: - 1. 系统翻译成功：指纹就是系统翻译那一格

    func testAppleEngineFingerprintStaysOnSystemSlot() {
        let fingerprint = TranslationService.fingerprint(for: .appleSystem, config: appleConfig)

        XCTAssertEqual(fingerprint.provider, .appleSystem, "系统翻译产出的译文必须记在 .appleSystem 名下")
        XCTAssertEqual(
            fingerprint.model,
            "system-on-device",
            "系统翻译的模型标识必须是稳定的 system-on-device，实际为 \(fingerprint.model)"
        )
        XCTAssertEqual(
            fingerprint,
            TranslationFingerprint(config: appleConfig),
            "系统翻译这一格必须与 HUD 前置拦截用的 provider 指纹一致，否则 0ms 秒开会失效"
        )
    }

    // MARK: - 2. 系统翻译失败回退 LLM：必须换槽（回退标记）

    func testLLMFallbackUnderAppleSystemUsesMarkerSlot() {
        let systemFingerprint = TranslationService.fingerprint(for: .appleSystem, config: appleConfig)
        let fallbackFingerprint = TranslationService.fingerprint(for: .llm, config: appleConfig)

        XCTAssertEqual(
            fallbackFingerprint.model,
            "system-on-device+llm-fallback",
            "从 .appleSystem 回退到 LLM 时必须打上回退标记，实际为 \(fallbackFingerprint.model)"
        )
        XCTAssertNotEqual(
            fallbackFingerprint,
            systemFingerprint,
            "回退结果绝不能与系统翻译撞格：撞了就等于把未翻译/降级文本锁进系统翻译的缓存槽"
        )

        // 直接钉住「撞键」这件事的后果：两格的缓存键必须不同
        let systemKey = MailCacheService.makeCacheKey(
            mailId: "m1",
            content: "hello",
            targetLang: .zhHans,
            fingerprint: systemFingerprint
        )
        let fallbackKey = MailCacheService.makeCacheKey(
            mailId: "m1",
            content: "hello",
            targetLang: .zhHans,
            fingerprint: fallbackFingerprint
        )
        XCTAssertNotEqual(systemKey, fallbackKey, "回退前后的缓存键必须不同，否则系统翻译的槽会被回退结果占住")
    }

    // MARK: - 3. 正常大模型路径：指纹与设置指纹一致

    func testLLMUnderDeepseekMatchesConfigFingerprint() {
        let deepseekConfig = TranslationConfig(
            provider: .deepseek,
            apiEndpoint: TranslationProvider.deepseek.defaultBaseURL,
            apiKey: "sk-test",
            modelName: "deepseek-chat"
        )

        XCTAssertEqual(
            TranslationService.fingerprint(for: .llm, config: deepseekConfig),
            TranslationFingerprint(config: deepseekConfig),
            "DeepSeek 正常路径必须与设置指纹逐字段一致，否则 HUD 的缓存键会对不上"
        )
        // 负控：换模型就必须换键
        let otherModelConfig = TranslationConfig(
            provider: .deepseek,
            apiEndpoint: TranslationProvider.deepseek.defaultBaseURL,
            apiKey: "sk-test",
            modelName: "deepseek-reasoner"
        )
        XCTAssertNotEqual(
            TranslationService.fingerprint(for: .llm, config: otherModelConfig),
            TranslationFingerprint(config: deepseekConfig),
            "换模型后指纹必须跟着变，不得沿用上一模型的缓存格"
        )
    }

    // MARK: - 4. HUD 读的槽必须由实际引擎指纹派生

    func testHUDCacheWriteUsesEffectiveFingerprint() {
        let providerFingerprint = TranslationFingerprint(config: appleConfig)
        let slot = EffectiveEngineSlot(providerFingerprint: providerFingerprint)

        // 分派阶段：系统翻译真能用 → 与 provider 指纹同一格
        slot.publish(
            EffectiveTranslationEngine(
                engine: .appleSystem,
                fingerprint: TranslationService.fingerprint(for: .appleSystem, config: appleConfig)
            )
        )
        XCTAssertEqual(slot.cacheFingerprint, providerFingerprint, "系统翻译可用时，HUD 的写入仍应落在系统翻译那一格")
        XCTAssertEqual(slot.effectiveEngine, .appleSystem)

        // 系统翻译失败 → 服务回退并重新发布；HUD 的写入必须跟着换格
        let fallbackFingerprint = TranslationService.fingerprint(for: .llm, config: appleConfig)
        slot.publish(EffectiveTranslationEngine(engine: .llm, fingerprint: fallbackFingerprint))

        XCTAssertEqual(slot.effectiveEngine, .llm, "回退后必须能看出实际用的是大模型")
        XCTAssertEqual(slot.cacheFingerprint, fallbackFingerprint, "HUD 的写入指纹必须等于实际引擎指纹")
        XCTAssertNotEqual(slot.cacheFingerprint, providerFingerprint, "HUD 不得再写回系统翻译那一格")

        // HUD 实际用来写缓存的键（与 HUDViewModel.cacheKey(forMail:...) 同一拼法）
        let hudKey = MailCacheService.makeCacheKey(
            mailId: "m1",
            content: "hello",
            targetLang: .zhHans,
            fingerprint: slot.cacheFingerprint
        )
        let systemSlotKey = MailCacheService.makeCacheKey(
            mailId: "m1",
            content: "hello",
            targetLang: .zhHans,
            fingerprint: providerFingerprint
        )
        XCTAssertNotEqual(hudKey, systemSlotKey, "HUD 写出的键必须是回退那一格，不得污染系统翻译的槽")
    }

    // MARK: - 5. 回退请求配置必须拼得出可用的 URL

    func testAppleFallbackRequestConfigHasResolvableURL() {
        let requestConfig = TranslationService.requestConfig(for: .llm, from: appleConfig)

        XCTAssertEqual(requestConfig.provider, .deepseek, "回退到 LLM 时 provider 必须换成档案里那一个")
        XCTAssertEqual(requestConfig.modelName, "deepseek-chat")
        XCTAssertEqual(requestConfig.apiKey, appleConfig.apiKey, "回退沿用同一个 API Key")

        let url = LLMClient.chatCompletionsURL(
            from: requestConfig.apiEndpoint,
            provider: requestConfig.provider
        )
        XCTAssertNotNil(url, "回退请求的 URL 必须可解析，实际 endpoint=\(requestConfig.apiEndpoint)")
        XCTAssertEqual(url?.absoluteString, "https://api.deepseek.com/v1/chat/completions")

        // 负控：不换配置直接拿系统翻译的 config 去发请求 → URL 必然 nil（这就是本轮修的坑）
        XCTAssertNil(
            LLMClient.chatCompletionsURL(
                from: appleConfig.apiEndpoint,
                provider: appleConfig.provider
            ),
            "系统翻译的 config 自身拼不出 URL，正是必须走 requestConfig 的原因"
        )
    }

    func testFallbackRequestConfigWorksWithoutStoredProfile() {
        // 调用方没带档案（例如 HUD 之外的新调用点）也不能回到 URLError(.badURL)
        let bareConfig = TranslationConfig(
            provider: .appleSystem,
            apiEndpoint: "",
            apiKey: "sk-test",
            modelName: TranslationProvider.appleSystem.defaultModel
        )
        let requestConfig = TranslationService.requestConfig(for: .llm, from: bareConfig)
        XCTAssertNotNil(
            LLMClient.chatCompletionsURL(from: requestConfig.apiEndpoint, provider: requestConfig.provider),
            "没有回退档案时必须兜底到 DeepSeek 官方端点，而不是空端点"
        )
    }

    func testRequestConfigLeavesNonAppleEnginesUntouched() {
        let deepseekConfig = TranslationConfig(
            provider: .deepseek,
            apiEndpoint: TranslationProvider.deepseek.defaultBaseURL,
            apiKey: "sk-test",
            modelName: "deepseek-chat"
        )
        XCTAssertEqual(
            TranslationService.requestConfig(for: .llm, from: deepseekConfig).apiEndpoint,
            deepseekConfig.apiEndpoint,
            "非系统翻译的 LLM 路径不得被改写"
        )
        XCTAssertEqual(
            TranslationService.requestConfig(for: .appleSystem, from: appleConfig).apiEndpoint,
            appleConfig.apiEndpoint,
            "系统翻译自己用的 config 不得被换"
        )
    }

    // MARK: - 6. 实际引擎要对用户可见

    func testEngineNoticeSurfacesSilentFallback() {
        XCTAssertEqual(
            TranslationService.engineNotice(provider: .appleSystem, engine: .llm, fallbackProvider: .deepseek),
            "系统翻译不可用，已回退到 DeepSeek",
            "用户选了离线翻译却实际用了 DeepSeek 时必须说出来"
        )
        XCTAssertEqual(
            TranslationService.engineNotice(provider: .appleSystem, engine: .mock, fallbackProvider: .deepseek),
            "系统翻译不可用，已回退到演示模式"
        )
        XCTAssertEqual(
            TranslationService.engineNotice(provider: .openai, engine: .mock, fallbackProvider: nil),
            "未配置 API Key，已回退到演示模式"
        )

        // 负控：没有降级时不得多话
        XCTAssertNil(TranslationService.engineNotice(provider: .appleSystem, engine: .appleSystem, fallbackProvider: .deepseek))
        XCTAssertNil(TranslationService.engineNotice(provider: .deepseek, engine: .llm, fallbackProvider: .deepseek))
        XCTAssertNil(TranslationService.engineNotice(provider: .agyCLI, engine: .agyCLI, fallbackProvider: nil))
    }
}
