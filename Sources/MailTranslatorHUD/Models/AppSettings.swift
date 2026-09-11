import Foundation
import SwiftUI

public enum TranslationProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case deepseek = "DeepSeek (推荐·高性价比)"
    case openai = "OpenAI (GPT-4o / 4o-mini)"
    case custom = "自定义 OpenAI 兼容接口"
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
        case .mock:
            return "mock-engine"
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

    public init(provider: TranslationProvider, apiEndpoint: String, apiKey: String, modelName: String) {
        self.provider = provider
        self.apiEndpoint = apiEndpoint
        self.apiKey = apiKey
        self.modelName = modelName
    }
}

@MainActor
public class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    @AppStorage("provider") public var provider: TranslationProvider = .deepseek
    @AppStorage("apiEndpoint") public var apiEndpoint: String = "https://api.deepseek.com/v1"
    @AppStorage("apiKey") public var apiKey: String = ""
    @AppStorage("modelName") public var modelName: String = "deepseek-chat"
    @AppStorage("targetLanguage") public var targetLanguage: TargetLanguage = .zhHans
    @AppStorage("autoSnapToMailWindow") public var autoSnapToMailWindow: Bool = true
    @AppStorage("keepWindowOnTop") public var keepWindowOnTop: Bool = true

    public init() {}

    public func toConfig() -> TranslationConfig {
        TranslationConfig(
            provider: provider,
            apiEndpoint: apiEndpoint,
            apiKey: apiKey,
            modelName: modelName
        )
    }

    public func resetToDefaults(for provider: TranslationProvider) {
        self.provider = provider
        self.apiEndpoint = provider.defaultBaseURL
        self.modelName = provider.defaultModel
    }
}
