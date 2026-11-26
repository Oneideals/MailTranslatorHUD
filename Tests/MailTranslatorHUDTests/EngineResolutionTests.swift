import XCTest
import MailTranslatorHUD

/// 钉死「用户选了什么 provider → 这次到底用哪个引擎」这条判定：
/// `TranslationService.resolveEngine(provider:apiKey:appleAvailable:)`
///
/// 这条判定值得单独测，是因为它一旦错了都是静默故障：
/// - 系统翻译明明可用却退回 LLM → 用户以为在用离线翻译，实际每封邮件都在花钱发请求；
/// - 系统翻译不可用却仍判 `.appleSystem` → 每次都抛错回退，等于永远多跑一轮无用功；
/// - 选了大模型却没填 Key 却判 `.llm` → 请求必然 401/空内容，整封邮件静默回退成原文。
/// 判定本身是纯函数（`appleAvailable` 由调用方探测后传入），所以不需要语言包、不需要网络即可覆盖。
final class EngineResolutionTests: XCTestCase {

    // MARK: - 1. 系统翻译可用：就用系统翻译

    func testAppleEngineWhenAvailable() {
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .appleSystem, apiKey: "", appleAvailable: true),
            .appleSystem,
            "系统翻译可用时必须走系统翻译，哪怕没配 API Key"
        )

        // 有 Key 也不能把系统翻译这条路抢走：用户选的就是离线翻译
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .appleSystem, apiKey: "sk-test", appleAvailable: true),
            .appleSystem,
            "有 API Key 时也必须优先用系统翻译，实际为 \(TranslationService.resolveEngine(provider: .appleSystem, apiKey: "sk-test", appleAvailable: true))"
        )
    }

    // MARK: - 2. 系统翻译不可用 + 有 Key：回退 LLM

    func testFallsBackToLLMWhenSystemUnavailable() {
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .appleSystem, apiKey: "sk-test", appleAvailable: false),
            .llm,
            "系统翻译不可用但配了 API Key 时必须回退 LLM，而不是让用户彻底没有译文"
        )
    }

    // MARK: - 3. 系统翻译不可用 + 没 Key：回退演示模式

    func testFallsBackToMockWithoutKey() {
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .appleSystem, apiKey: "", appleAvailable: false),
            .mock,
            "系统翻译不可用又没配 API Key 时必须回退演示模式"
        )

        // 纯空白不算「填了 Key」：否则会发出一个必然 401 的请求
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .appleSystem, apiKey: "   ", appleAvailable: false),
            .mock,
            "API Key 只有空白字符时不得判成 .llm"
        )
    }

    // MARK: - 4. AGy CLI 与演示模式：原样透传

    func testAgyAndMockProviders() {
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .agyCLI, apiKey: "", appleAvailable: false),
            .agyCLI,
            "AGy CLI 走本机进程，不需要 API Key，判定不得被 Key 影响"
        )
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .agyCLI, apiKey: "sk-test", appleAvailable: true),
            .agyCLI,
            "系统翻译可用也不能把 AGy CLI 顶掉：用户选的是本地 CLI"
        )
        XCTAssertEqual(
            TranslationService.resolveEngine(provider: .mock, apiKey: "sk-test", appleAvailable: true),
            .mock,
            "演示模式必须原样透传，不得因为配了 Key 就偷偷发真实请求"
        )
    }

    // MARK: - 5. 大模型 provider：有 Key 走 LLM

    func testLLMProvidersUseLLM() {
        for provider in [TranslationProvider.deepseek, .openai, .custom] {
            XCTAssertEqual(
                TranslationService.resolveEngine(provider: provider, apiKey: "sk-test", appleAvailable: false),
                .llm,
                "\(provider.rawValue) 配了 API Key 必须走 LLM"
            )
        }
    }
}
