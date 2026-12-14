import Foundation

public struct EmailParagraph: Identifiable, Equatable, Codable {
    public let id: UUID
    public var original: String
    public var translated: String?
    public var isLoading: Bool
    /// 失败段落显示原文占位，但不能被当成完整译文缓存。
    public var translationError: String?

    public init(id: UUID = UUID(), original: String, translated: String? = nil, isLoading: Bool = false, translationError: String? = nil) {
        self.id = id
        self.original = original
        self.translated = translated
        self.isLoading = isLoading
        self.translationError = translationError
    }
}

public struct ReplySuggestion: Identifiable, Equatable, Codable {
    public let id: UUID
    public var tone: String
    public var text: String

    public init(id: UUID = UUID(), tone: String, text: String) {
        self.id = id
        self.tone = tone
        self.text = text
    }
}

public struct EmailMessage: Identifiable, Equatable, Codable {
    public let id: String
    public var subject: String
    public var sender: String
    public var date: String
    public var rawContent: String
    public var paragraphs: [EmailParagraph]
    public var summary: String?
    public var actionItems: [String]
    public var replySuggestions: [ReplySuggestion]
    public var isSummaryLoading: Bool

    /// 摘要可以尚未生成，但未完成的正文不能作为完整译文命中缓存。
    public var isTranslationComplete: Bool {
        paragraphs.allSatisfy { !$0.isLoading && $0.translated != nil && $0.translationError == nil }
    }

    public init(
        id: String = UUID().uuidString,
        subject: String,
        sender: String,
        date: String,
        rawContent: String,
        paragraphs: [EmailParagraph] = [],
        summary: String? = nil,
        actionItems: [String] = [],
        replySuggestions: [ReplySuggestion] = [],
        isSummaryLoading: Bool = false
    ) {
        self.id = id
        self.subject = subject
        self.sender = sender
        self.date = date
        self.rawContent = rawContent
        self.paragraphs = paragraphs
        self.summary = summary
        self.actionItems = actionItems
        self.replySuggestions = replySuggestions
        self.isSummaryLoading = isSummaryLoading
    }
}

public enum TranslationStatus: Equatable {
    case idle
    case waitingForSelection
    case loadingMail
    case translating(progress: Double)
    case success
    case error(String)

    public var message: String {
        switch self {
        case .idle:
            return "就绪"
        case .waitingForSelection:
            return "请在“邮件”中选择一封邮件..."
        case .loadingMail:
            return "正在获取当前邮件..."
        case .translating(let progress):
            let pct = max(1, min(100, Int(progress * 100)))
            if pct < 25 {
                return "正在解析邮件结构 (\(pct)%)..."
            } else if pct < 50 {
                return "AI 正在理解上下文 (\(pct)%)..."
            } else if pct < 75 {
                return "正在逐段双语翻译 (\(pct)%)..."
            } else if pct < 90 {
                return "正在提炼要点与回复建议 (\(pct)%)..."
            } else if pct < 100 {
                return "正在优化排版格式 (\(pct)%)..."
            } else {
                return "翻译完成 (100%)"
            }
        case .success:
            return "翻译完成"
        case .error(let msg):
            return "错误: \(msg)"
        }
    }

    public var stageTitle: String {
        switch self {
        case .idle:
            return "就绪"
        case .waitingForSelection:
            return "等待选择邮件"
        case .loadingMail:
            return "正在提取邮件内容..."
        case .translating(let progress):
            let pct = max(1, min(100, Int(progress * 100)))
            if pct < 25 {
                return "解析邮件结构与上下文"
            } else if pct < 50 {
                return "AI 深度理解与语义分析"
            } else if pct < 75 {
                return "逐段高保真双语翻译"
            } else if pct < 90 {
                return "提炼核心要点与拟定回复草稿"
            } else if pct < 100 {
                return "校验格式与排版呈现"
            } else {
                return "翻译完成"
            }
        case .success:
            return "翻译完成"
        case .error:
            return "操作未完成"
        }
    }
}

extension Notification.Name {
    public static let mailSelectionDidChange = Notification.Name("MailTranslatorHUD.mailSelectionDidChange")
    public static let hudVisibilityDidChange = Notification.Name("MailTranslatorHUD.hudVisibilityDidChange")
}
