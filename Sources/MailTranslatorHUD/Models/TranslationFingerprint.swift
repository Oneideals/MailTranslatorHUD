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

    public init(provider: TranslationProvider, model: String, promptVersion: String = "v1") {
        self.provider = provider
        self.model = model
        self.promptVersion = promptVersion
    }

    /// 直接由当前设置产出的翻译配置构造指纹，供各处缓存键调用点复用
    public init(config: TranslationConfig) {
        self.init(provider: config.provider, model: config.modelName)
    }

    /// provider 的稳定字符串形态，仅用于拼装缓存键
    public var providerRaw: String {
        provider.rawValue
    }
}
