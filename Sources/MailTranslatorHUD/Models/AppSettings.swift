import Foundation
import SwiftUI

public enum TranslationProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case deepseek = "DeepSeek (推荐·高性价比)"
    case openai = "OpenAI (GPT-4o / 4o-mini)"
    case custom = "自定义 OpenAI 兼容接口"
    case agyCLI = "Google Antigravity (本地 AGy CLI)"
    case appleSystem = "Apple 系统翻译（离线·macOS 26+）"
    case mock = "演示离线模式 (无需 API Key)"

    public var id: String { rawValue }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek:
            return "https://api.deepseek.com/v1"
        case .openai:
            return "https://api.openai.com/v1"
        case .custom:
            return "https://api.example.com/v1"
        case .agyCLI:
            return ""
        case .appleSystem:
            // 系统翻译在本机完成，没有可填的 HTTP 端点
            return ""
        case .mock:
            return ""
        }
    }

    public var defaultModel: String {
        switch self {
        case .deepseek:
            return "deepseek-chat"
        case .openai:
            return "gpt-4o-mini"
        case .custom:
            return "gpt-3.5-turbo"
        case .agyCLI:
            return "gemini-4-hydrogen-high"
        case .appleSystem:
            // 不是真正的模型名：它只是系统翻译在缓存指纹里的稳定标识
            return "system-on-device"
        case .mock:
            return "mock-engine"
        }
    }

    /// 是否走 OpenAI 兼容的 HTTP 接口（只有这三种 provider 需要 API Key / 端点 / 模型名）
    ///
    /// 系统翻译在设备本地完成、AGy CLI 继承本地登录态、演示模式本就不联网，
    /// 设置页据此决定要不要显示 API Key 区块与「测试 API 连接」按钮。
    public var requiresAPIKey: Bool {
        switch self {
        case .deepseek, .openai, .custom:
            return true
        case .agyCLI, .appleSystem, .mock:
            return false
        }
    }

    /// 把任意端点字符串收敛成「真能拼出请求 URL」的那一个
    ///
    /// 空串在 `LLMClient.chatCompletionsURL(from:provider:)` 里必然返回 nil，请求会以
    /// `URLError(.badURL)` 失败。档案里存着空端点（手改 plist / 切换 provider 时被重置）
    /// 与没填是同一件事，一律回落该 provider 的默认端点。
    public func usableEndpoint(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultBaseURL : trimmed
    }

    /// 把任意模型字符串收敛成「真能发给 HTTP 接口」的那一个
    ///
    /// `system-on-device` 是系统翻译在缓存指纹里的稳定标识（见 `defaultModel`），不是模型名。
    /// 它一旦被记进回退档案，回退请求就会带着 `"model": "system-on-device"` 发出去，
    /// 接口回 HTTP 400 —— 整封邮件静默退化成原文。所以空串与它一律按「没填」处理。
    public func usableModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != TranslationProvider.appleSystem.defaultModel else {
            return defaultModel
        }
        return trimmed
    }

    /// ACP 目前可用的模型 ID（本机 agy v1.5.21 实测）
    public static let availableAGyModels: [String] = [
        "gemini-4-hydrogen-high",
        "gemini-4-hydrogen-xhigh",
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low"
    ]

    /// 把旧版模型 ID 映射到当前 ACP 可用的 ID（纯函数，便于测试）
    ///
    /// 老用户偏好里可能存着 agy v1.5 之前用的 flash / pro / Claude ID，这些 ID 在
    /// `agy acp` 的 `session/set_model` 中已经不存在。发之前统一收敛，避免请求失败。
    /// 已经是当前可用 ID 的原样返回；未知的非空 ID 保留交给 agy 自己判定（未来新增模型
    /// 不必等 App 更新才能用），空白按默认模型处理。
    public static func normalizedAGyModelID(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return TranslationProvider.agyCLI.defaultModel }
        if availableAGyModels.contains(trimmed) { return trimmed }
        switch trimmed {
        case "gemini-3.8-flash-high", "gemini-3.7-flash-high", "gemini-3.1-pro-high",
             "claude-sonnet-4-6", "claude-opus-4-6-thinking":
            return TranslationProvider.agyCLI.defaultModel
        default:
            return trimmed
        }
    }

    /// 界面文案里用的短名（如「系统翻译不可用，已回退到 DeepSeek」）
    public var displayShortName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .openai: return "OpenAI"
        case .custom: return "自定义接口"
        case .agyCLI: return "AGy CLI"
        case .appleSystem: return "系统翻译"
        case .mock: return "演示模式"
        }
    }
}

public enum TargetLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case fr = "fr"
    case de = "de"
    case es = "es"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhHans: return "简体中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .es: return "Español"
        }
    }
}

public enum HUDLinkageMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case reading
    case pinned
    public var id: String { rawValue }
    public var displayName: String { self == .reading ? "阅读伴随" : "固定显示" }
}

public enum ViewDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case bilingual = "双语对照"
    case translatedOnly = "仅看译文"
    case summaryAndReply = "AI摘要&回复"

    public var id: String { rawValue }
}

/// 系统翻译失败时回退用的大模型档案
///
/// 为什么单独记一份：`.appleSystem` 的端点按定义是空串（本机完成，没有可填的 HTTP 端点），
/// 选中它时 `apiEndpoint` 会被重置成 ""。若回退时直接拿当前 `config` 去发请求，
/// `LLMClient.chatCompletionsURL(from: "", provider: .appleSystem)` 必然返回 nil，
/// 请求以 `URLError(.badURL)` 失败，整封邮件被当成「翻译完成」静默退化成原文并落缓存。
/// 所以「用户在设置里填过的那套大模型」必须单独存下来，回退才有东西可发。
public struct LLMFallbackProfile: Sendable, Equatable {
    /// 大模型 provider（只会是需要 API Key 的那三种）
    public let provider: TranslationProvider
    /// HTTP 端点（可能是空串以外的任意合法 base URL）
    public let endpoint: String
    /// 模型名
    public let model: String

    public init(provider: TranslationProvider, endpoint: String, model: String) {
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
    }
}

public enum TranslationStreamingMode: String, CaseIterable, Identifiable, Sendable {
    case automatic = "自动检测"
    case disabled = "关闭流式"
    case required = "强制流式"
    public var id: String { rawValue }
}

public struct TranslationConfig: Sendable {
    public let provider: TranslationProvider
    public let apiEndpoint: String
    public let apiKey: String
    public let modelName: String
    public let agyPath: String
    /// HTTP 翻译受控并发，脏偏好收敛至 1...4。
    public let maxConcurrentRequests: Int
    public let streamingMode: TranslationStreamingMode
    public let prioritizeFirstScreen: Bool
    public let useParagraphCache: Bool
    /// 系统翻译失败时回退用的大模型档案；调用方没提供时由 `TranslationService.requestConfig(for:from:)` 兜底
    public let llmFallback: LLMFallbackProfile?

    public init(
        provider: TranslationProvider,
        apiEndpoint: String,
        apiKey: String,
        modelName: String,
        agyPath: String = "",
        llmFallback: LLMFallbackProfile? = nil,
        maxConcurrentRequests: Int = 2,
        streamingMode: TranslationStreamingMode = .automatic,
        prioritizeFirstScreen: Bool = true,
        useParagraphCache: Bool = true
    ) {
        self.provider = provider
        self.apiEndpoint = apiEndpoint
        self.apiKey = apiKey
        self.modelName = modelName
        self.agyPath = agyPath
        self.llmFallback = llmFallback
        self.maxConcurrentRequests = min(4, max(1, maxConcurrentRequests))
        self.streamingMode = streamingMode
        self.prioritizeFirstScreen = prioritizeFirstScreen
        self.useParagraphCache = useParagraphCache
    }
}

@MainActor
public class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    @AppStorage("provider") public var provider: TranslationProvider = .deepseek
    @AppStorage("apiEndpoint") public var apiEndpoint: String = "https://api.deepseek.com/v1"
    @AppStorage("apiKey") public var apiKey: String = ""
    @AppStorage("modelName") public var modelName: String = "deepseek-chat"
    @AppStorage("agyPath") public var agyPath: String = ""
    @AppStorage("maxConcurrentTranslationRequests") public var maxConcurrentRequests: Int = 2
    @AppStorage("translationStreamingMode") public var streamingMode: TranslationStreamingMode = .automatic
    @AppStorage("prioritizeFirstScreen") public var prioritizeFirstScreen: Bool = true
    @AppStorage("useParagraphCache") public var useParagraphCache: Bool = true
    @AppStorage("prefetchNearbyMail") public var prefetchNearbyMail: Bool = false
    @AppStorage("prefetchDailyLimit") public var prefetchDailyLimit: Int = 10
    @AppStorage(AppSettings.targetLanguageDefaultsKey) public var targetLanguage: TargetLanguage = .zhHans
    @AppStorage("autoSnapToMailWindow") public var autoSnapToMailWindow: Bool = true
    @AppStorage("keepWindowOnTop") public var keepWindowOnTop: Bool = true
    @AppStorage("autoLinkWithMailApp") public var autoLinkWithMailApp: Bool = true
    @AppStorage("hudLinkageMode") public var hudLinkageMode: HUDLinkageMode = .reading
    @AppStorage("followSelectedMail") public var followSelectedMail: Bool = true

    /// 下面三项是「最后一套大模型配置」的存档：切到系统翻译会清空 apiEndpoint / modelName，
    /// 而回退到 LLM 时必须还能拼出一个可用的请求 URL（见 `LLMFallbackProfile`）。
    @AppStorage("llmFallbackProvider") public var llmFallbackProvider: TranslationProvider = .deepseek
    @AppStorage("llmFallbackEndpoint") public var llmFallbackEndpoint: String = TranslationProvider.deepseek.defaultBaseURL
    @AppStorage("llmFallbackModel") public var llmFallbackModel: String = TranslationProvider.deepseek.defaultModel

    public init() {}

    /// 目标语言在 `UserDefaults` 里的键
    ///
    /// 抽成常量是因为翻译管线要用**非隔离**的方式读它（见 `currentTargetLanguage`）：
    /// `AppSettings` 是 `@MainActor`，而 `@AppStorage` 的落点就是 `UserDefaults.standard`，
    /// 两边必须指着同一格，否则「当前目标语言」会出现两个真相。
    nonisolated public static let targetLanguageDefaultsKey = "targetLanguage"

    /// 「当前」目标语言的非隔离读取口
    ///
    /// 为什么不用 `AppSettings.shared.targetLanguage`：那要求 `await` 一次主线程跳转，
    /// 而调用点就在翻译管线的取消 / 回退判定里 —— 让「要不要取消」这件事去等主线程，
    /// 正好会在用户改设置的那一瞬间互相等待。
    /// 读不到（键不存在）时与本类 `@AppStorage` 的默认值一致：`.zhHans`。
    nonisolated public static var currentTargetLanguage: TargetLanguage {
        let raw = UserDefaults.standard.string(forKey: targetLanguageDefaultsKey) ?? ""
        return TargetLanguage(rawValue: raw) ?? .zhHans
    }

    /// 自动探测本地存在的 agy 命令行工具绝对路径
    nonisolated public static func detectLocalAGyPath() -> String? {
        let fileManager = FileManager.default
        let home = ProcessInfo.processInfo.environment["HOME"] ?? ("~" as NSString).expandingTildeInPath
        let candidates = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy"
        ]
        for path in candidates {
            if fileManager.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// 获取有效的 AGy 执行路径（优先使用设置中的自定义路径，若为空则自动探测）
    public func resolvedAGyPath() -> String {
        let trimmed = agyPath.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            return (trimmed as NSString).expandingTildeInPath
        }
        return Self.detectLocalAGyPath() ?? "agy"
    }

    public func toConfig() -> TranslationConfig {
        TranslationConfig(
            provider: provider,
            apiEndpoint: apiEndpoint,
            apiKey: apiKey,
            modelName: modelName,
            agyPath: resolvedAGyPath(),
            llmFallback: llmFallbackProfile(),
            maxConcurrentRequests: maxConcurrentRequests,
            streamingMode: streamingMode,
            prioritizeFirstScreen: prioritizeFirstScreen,
            useParagraphCache: useParagraphCache
        )
    }

    /// 系统翻译失败时真正要发请求的那套配置
    ///
    /// 当前 provider 就需要 HTTP 时，回退档案就是「现在这套」——用户刚改过的端点/模型立即生效；
    /// 否则（系统翻译 / AGy / 演示）用上次离开 HTTP provider 时记下的那一套。
    public func llmFallbackProfile() -> LLMFallbackProfile {
        if provider.requiresAPIKey {
            return LLMFallbackProfile(
                provider: provider,
                endpoint: provider.usableEndpoint(apiEndpoint),
                model: provider.usableModelName(modelName)
            )
        }

        // 存档里只会写入 requiresAPIKey 的 provider；真读到别的值（旧偏好 / 手改 plist）也修回
        // DeepSeek —— 否则回退请求拿着空端点会直接抛 URLError(.badURL)，又退回「整封原文」那条老路。
        let storedProvider: TranslationProvider = llmFallbackProvider.requiresAPIKey ? llmFallbackProvider : .deepseek
        // 读到脏值也不能原样发出去：旧版本曾在档案里留下 `system-on-device`，空串同理。
        return LLMFallbackProfile(
            provider: storedProvider,
            endpoint: storedProvider.usableEndpoint(llmFallbackEndpoint),
            model: storedProvider.usableModelName(llmFallbackModel)
        )
    }

    /// 切换服务商：先把**离开的那个** provider 的大模型配置记进回退档案，再重置成新 provider 的默认值
    ///
    /// `previousProvider` 必须由调用方从 `.onChange` 的 `oldValue` 传进来。SwiftUI 的 `Picker` 绑定
    /// `$settings.provider` 会**先**把新值写进 `@AppStorage`，`.onChange` 才回调；回调里读 `self.provider`
    /// 已经是**新**那一个，于是：切到系统翻译时 `requiresAPIKey` 为 false，归档整段被跳过（档案永远停在
    /// 默认值）；反过来切回大模型时归档又会把刚写上的 `system-on-device` 记进去 —— 之后每次回退请求都带着
    /// 这个假模型名打到 `api.deepseek.com`，HTTP 400，整封邮件静默退化成原文。
    public func resetToDefaults(for newProvider: TranslationProvider, from previousProvider: TranslationProvider) {
        archiveFallbackProfile(from: previousProvider)
        self.provider = newProvider
        self.apiEndpoint = newProvider.defaultBaseURL
        self.modelName = newProvider.defaultModel
    }

    /// 把「离开的那一套」记进回退档案
    ///
    /// 只有需要 HTTP 的 provider 才有可记的东西：系统翻译 / AGy / 演示的端点与模型名
    /// 要么是空串，要么（`system-on-device`）根本不是能发出去的模型名，记进去就是污染档案。
    private func archiveFallbackProfile(from outgoing: TranslationProvider) {
        guard outgoing.requiresAPIKey else { return }
        llmFallbackProvider = outgoing
        llmFallbackEndpoint = outgoing.usableEndpoint(apiEndpoint)
        llmFallbackModel = outgoing.usableModelName(modelName)
    }
}
