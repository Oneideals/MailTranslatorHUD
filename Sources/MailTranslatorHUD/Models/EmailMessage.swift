import Foundation

public struct EmailParagraph: Identifiable, Equatable {
    public let id: UUID
    public var original: String
    public var translated: String?
    public var isLoading: Bool

    public init(id: UUID = UUID(), original: String, translated: String? = nil, isLoading: Bool = false) {
        self.id = id
        self.original = original
        self.translated = translated
        self.isLoading = isLoading
    }
}

public struct ReplySuggestion: Identifiable, Equatable {
    public let id: UUID
    public var tone: String
    public var text: String

    public init(id: UUID = UUID(), tone: String, text: String) {
        self.id = id
        self.tone = tone
        self.text = text
    }
}

public struct EmailMessage: Identifiable, Equatable {
    public let id: String
    public var subject: String
    public var sender: String
    public var date: String
    public var rawContent: String
    public var paragraphs: [EmailParagraph]
    public var summary: String?
    public var actionItems: [String]
    public var replySuggestions: [ReplySuggestion]

    public init(
        id: String = UUID().uuidString,
        subject: String,
        sender: String,
        date: String,
        rawContent: String,
        paragraphs: [EmailParagraph] = [],
        summary: String? = nil,
        actionItems: [String] = [],
        replySuggestions: [ReplySuggestion] = []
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
    }
}

public enum TranslationStatus: Equatable {
    case idle
    case loadingMail
    case translating(progress: Double)
    case success
    case error(String)

    public var message: String {
        switch self {
        case .idle:
            return "就绪"
        case .loadingMail:
            return "正在获取当前邮件..."
        case .translating(let progress):
            if progress > 0 {
                return "正在翻译 (\(Int(progress * 100))%)..."
            } else {
                return "正在调用 AI 翻译与提炼..."
            }
        case .success:
            return "翻译完成"
        case .error(let msg):
            return "错误: \(msg)"
        }
    }
}
