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
            return "gemini-3.8-flash-high"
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

public enum ViewDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case bilingual = "双语对照"
    case translatedOnly = "仅看译文"
    case summaryAndReply = "AI摘要&回复"

    public var id: String { rawValue }
}

public struct TranslationConfig: Sendable {
    public let provider: TranslationProvider
    public let apiEndpoint: String
    public let apiKey: String
    public let modelName: String
    public let agyPath: String

    public init(
        provider: TranslationProvider,
        apiEndpoint: String,
        apiKey: String,
        modelName: String,
        agyPath: String = ""
    ) {
        self.provider = provider
        self.apiEndpoint = apiEndpoint
        self.apiKey = apiKey
        self.modelName = modelName
        self.agyPath = agyPath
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
    @AppStorage("targetLanguage") public var targetLanguage: TargetLanguage = .zhHans
    @AppStorage("autoSnapToMailWindow") public var autoSnapToMailWindow: Bool = true
    @AppStorage("keepWindowOnTop") public var keepWindowOnTop: Bool = true
    @AppStorage("autoLinkWithMailApp") public var autoLinkWithMailApp: Bool = true

    public init() {}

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
            agyPath: resolvedAGyPath()
        )
    }

    public func resetToDefaults(for provider: TranslationProvider) {
        self.provider = provider
        self.apiEndpoint = provider.defaultBaseURL
        self.modelName = provider.defaultModel
    }
}
