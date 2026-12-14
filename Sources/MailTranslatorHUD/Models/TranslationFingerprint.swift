import Foundation

/// 翻译指纹：一次翻译请求中，除「邮件正文 + 目标语言」以外、同样决定译文内容的所有输入维度
///
/// 缓存键把 provider、模型名与提示词版本一起算进 SHA256，用户换 provider / 换模型 / 升级提示词后，
/// 旧译文不会再被误命中 —— 修掉「切到 deepseek-reasoner 后重看旧邮件，仍然显示 deepseek-chat 译文」的问题。
public struct TranslationFingerprint: Sendable, Hashable {
    /// 实际产出译文的翻译引擎
    public let provider: TranslationProvider
    /// 该引擎使用的模型标识（如 `deepseek-chat`）
    public let model: String
    /// 提示词模板版本号；提示词正文改动时必须同步升版本，旧缓存才会失效
    public let promptVersion: String
    /// 自定义供应商即使同名模型也不能跨端点命中；不含 API Key。
    public let endpoint: String

    public init(provider: TranslationProvider, model: String, promptVersion: String = "v1", endpoint: String = "") {
        self.provider = provider
        self.model = model
        self.promptVersion = promptVersion
        self.endpoint = endpoint
    }

    /// HTTP 提示词加入上下文，版本升级只失效在线译文，不影响离线缓存。
    public init(config: TranslationConfig) {
        self.init(provider: config.provider, model: config.modelName,
                  promptVersion: config.provider.requiresAPIKey ? "v2-context" : "v1",
                  endpoint: config.provider.requiresAPIKey
                    ? (LLMClient.chatCompletionsURL(from: config.apiEndpoint, provider: config.provider)?.absoluteString ?? config.apiEndpoint)
                    : "")
    }

    /// provider 的稳定字符串形态，仅用于拼装缓存键
    public var providerRaw: String {
        provider.rawValue
    }
}
