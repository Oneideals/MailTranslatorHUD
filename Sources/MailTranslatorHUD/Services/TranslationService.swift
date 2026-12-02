import Foundation
import NaturalLanguage

#if canImport(Translation)
import Translation
#endif

/// 一次翻译请求**实际**使用的引擎
///
/// 与 `TranslationProvider` 刻意分成两个类型：provider 是「用户想要什么」，
/// engine 是「这次真的用了什么」。系统翻译不可用、或没配 API Key 时两者会分叉，
/// 而回退逻辑与缓存指纹都必须以 engine 为准。
public enum TranslationEngine: Sendable, Equatable {
    /// Apple 系统翻译（离线，在本机完成）
    case appleSystem
    /// OpenAI 兼容的大模型 HTTP 接口
    case llm
    /// 本地 AGy CLI
    case agyCLI
    /// 演示离线模式
    case mock
}

/// 引擎分派层自己产生的错误
///
/// 系统翻译这几种失败对用户来说都是「这一次用不了系统翻译」，由 `TranslationService`
/// 统一回退到 LLM / 演示路径；分得这么细是为了日志与排障能看出到底死在哪一步。
public enum TranslationEngineError: Error, Equatable {
    /// 本机（或当前 SDK）根本用不了系统翻译
    case appleSystemUnavailable
    /// 会话宿主还没交出与本目标语言一致的会话（视图未装载 / 刚切目标语言且一直没等到 / 会话已被顶掉）
    case appleSessionUnavailable
}

/// 一次翻译的结局
///
/// 失败在这里不是「抛错走人」，而是一种**必须被看见、且不得落缓存**的结果：
/// 批量通道整封回退原文时，`translated` 与 `original` 逐字节相同，一旦写进缓存，
/// 用户重开这封邮件就是 0ms 命中 —— 翻译永远不会再发生，而界面上还写着
/// 「全部 N 段翻译就绪 (100%)」。所以它不是内部细节，得顺着 `onOutcome` 摆到界面上。
public enum TranslationOutcome: Sendable, Equatable {
    /// 拿到了译文（可能来自缓存回放）
    case translated
    /// 整封降级为原文：这一封一个字都没翻，`notice` 是要摆到界面上的那句话
    case degradedToOriginal(notice: String)

    /// 降级时给用户看的那句话
    ///
    /// 后半句「点击重新翻译」是刻意的：此刻唯一有用的动作就是重试，
    /// 提示语不把入口指出来，用户只会盯着原文发愣。
    public static let degradedToOriginalNotice = "翻译失败，已显示原文 · 点击重新翻译"

    public var isDegraded: Bool {
        if case .degradedToOriginal = self { return true }
        return false
    }

    /// 非降级时为 nil
    public var notice: String? {
        if case .degradedToOriginal(let notice) = self { return notice }
        return nil
    }
}

/// 本次翻译实际使用的引擎，以及由它决定的缓存指纹
public struct EffectiveTranslationEngine: Sendable, Equatable {
    public let engine: TranslationEngine
    public let fingerprint: TranslationFingerprint

    public init(engine: TranslationEngine, fingerprint: TranslationFingerprint) {
        self.engine = engine
        self.fingerprint = fingerprint
    }
}

/// 「实际使用引擎」的发布口
///
/// 为什么不在 HUD 里自己算：HUD 在流式回调里就要写缓存（用户切走邮件再切回来要 0ms 秒开），
/// 而缓存键只能由**真正产出译文**的引擎决定。系统翻译失败回退 LLM 时，HUD 若继续按 provider
/// 拼键，回退译文就会写进系统翻译那一格 —— 用户装好语言包之后，前端缓存前置拦截会一直命中
/// 那份其实没翻译的旧文本，系统翻译永远不会再被尝试。
/// 服务在分派（以及回退）时调 `publish`，HUD 的每一次写入都读 `cacheFingerprint`。
public final class EffectiveEngineSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: TranslationEngine?
    private var fingerprint: TranslationFingerprint

    public init(providerFingerprint: TranslationFingerprint) {
        self.fingerprint = providerFingerprint
    }

    public func publish(_ effective: EffectiveTranslationEngine) {
        lock.lock()
        defer { lock.unlock() }
        engine = effective.engine
        fingerprint = effective.fingerprint
    }

    /// 缓存键必须用这个指纹（HUD 所有写入的唯一来源）
    public var cacheFingerprint: TranslationFingerprint {
        lock.lock()
        defer { lock.unlock() }
        return fingerprint
    }

    /// 已解析出的实际引擎；还没解析出来时为 nil
    public var effectiveEngine: TranslationEngine? {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }

    /// 这一次翻译的结局
    ///
    /// 与「实际用哪个引擎」同住一个槽位：两者都是「这一封到底发生了什么事」的一部分，
    /// 而 HUD 的每一次缓存写入和读数文案都要同时参照它们。
    private var outcome: TranslationOutcome = .translated

    public func publishOutcome(_ outcome: TranslationOutcome) {
        lock.lock()
        defer { lock.unlock() }
        self.outcome = outcome
    }

    /// 整封降级为原文时为 true（这一封一个字都没翻）
    ///
    /// 缓存写入必须先问它：降级结果的译文与原文逐字节相同，写进缓存就是「永远不再翻译」。
    public var isDegraded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return outcome.isDegraded
    }
}

public final class TranslationService: Sendable {
    public static let shared = TranslationService()

    private let customSession: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 300
        self.customSession = URLSession(configuration: config)
    }

    /// 智能检测文本是否为中文（排除日文假名与韩文，结合 CJK 汉字密度与系统级 NLP 语言识别）
    public static func isChineseText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let sample = String(trimmed.prefix(2000))
        var cjkCount = 0
        var validCharCount = 0

        for scalar in sample.unicodeScalars {
            // 排除假名 (日文 Hiragana 0x3040...0x309F, Katakana 0x30A0...0x30FF)
            if (0x3040...0x309F).contains(scalar.value) || (0x30A0...0x30FF).contains(scalar.value) {
                return false
            }
            // 排除韩文 (Hangul Syllables 0xAC00...0xD7AF, Jamo 0x1100...0x11FF)
            if (0xAC00...0xD7AF).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value) {
                return false
            }

            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            validCharCount += 1

            // 汉字范围: 常用汉字 0x4E00...0x9FFF, 扩展A 0x3400...0x4DBF, 扩展B 0x20000...0x2A6DF
            if (0x4E00...0x9FFF).contains(scalar.value) ||
               (0x3400...0x4DBF).contains(scalar.value) ||
               (0x20000...0x2A6DF).contains(scalar.value) {
                cjkCount += 1
            }
        }

        guard validCharCount > 0 else { return false }
        let cjkRatio = Double(cjkCount) / Double(validCharCount)

        // 汉字比例超过 18% 判定为中文
        if cjkRatio >= 0.18 {
            return true
        }

        // 双重核验：调用 Apple 系统级 NaturalLanguage 框架
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        if let dominant = recognizer.dominantLanguage {
            return dominant == .simplifiedChinese || dominant == .traditionalChinese
        }

        return false
    }

    // MARK: - 文本智能清洗与段落分段（含免责声明剪枝）

    /// 识别邮件末尾常见的通用合规法律免责、退订及模板噪声行
    private func isDisclaimerOrFooterLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("confidentiality notice") ||
            lower.contains("this e-mail and any files transmitted") ||
            lower.contains("this email and any files transmitted") ||
            lower.contains("the information contained in this message is") ||
            lower.contains("if you are not the intended recipient") ||
            lower.contains("please notify the sender immediately") ||
            lower.contains("unsubscribe from this list") ||
            lower.contains("click here to unsubscribe") ||
            lower.contains("to unsubscribe, please") ||
            lower.contains("this email was sent to") ||
            lower.contains("view our privacy policy") ||
            lower.contains("all rights reserved.") {
            return true
        }
        return false
    }

    /// 将纯文本智能清洗与分段，保持段落自然独立与对齐，并剔除法律免责与模板噪声
    public func splitIntoParagraphs(text: String) -> [EmailParagraph] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let rawLines = normalized.components(separatedBy: "\n")
        var cleanedLines: [String] = []

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "￼" ||
                trimmed.lowercased() == "view in browser" ||
                trimmed.lowercased().starts(with: "to view this email as a web page") ||
                isDisclaimerOrFooterLine(trimmed) {
                continue
            }
            cleanedLines.append(trimmed)
        }

        var paragraphs: [String] = []
        var currentLines: [String] = []

        func flushCurrent() {
            let joined = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                paragraphs.append(joined)
            }
            currentLines.removeAll()
        }

        for line in cleanedLines {
            if line.isEmpty {
                flushCurrent()
                continue
            }

            let isList = isListItemLine(line)
            let isGreeting = isGreetingLine(line)
            let isSignoff = isSignoffLine(line)
            let isHeader = isSectionHeaderLine(line)

            if isList || isGreeting || isSignoff || isHeader {
                flushCurrent()
                currentLines.append(line)
                if isGreeting || isHeader || isSignoff {
                    flushCurrent()
                }
            } else {
                if currentLines.isEmpty {
                    currentLines.append(line)
                } else {
                    let prevLine = currentLines.last!
                    let prevTrimmed = prevLine.trimmingCharacters(in: .whitespaces)
                    let prevEndsWithPunctuation = prevTrimmed.hasSuffix(".") || prevTrimmed.hasSuffix("!") || prevTrimmed.hasSuffix("?")
                        || prevTrimmed.hasSuffix("。") || prevTrimmed.hasSuffix("！") || prevTrimmed.hasSuffix("？")
                        || prevTrimmed.hasSuffix(":") || prevTrimmed.hasSuffix("：") || prevTrimmed.hasSuffix(";") || prevTrimmed.hasSuffix("；")

                    if prevEndsWithPunctuation {
                        flushCurrent()
                        currentLines.append(line)
                    } else {
                        let isPrevCJK = prevTrimmed.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
                        let isCurrCJK = line.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }

                        if isPrevCJK || isCurrCJK {
                            currentLines[currentLines.count - 1] = prevLine + line
                        } else {
                            currentLines[currentLines.count - 1] = prevLine + " " + line
                        }
                    }
                }
            }
        }
        flushCurrent()

        let validParagraphs = paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if validParagraphs.isEmpty {
            return [EmailParagraph(original: "(正文为空)")]
        }

        return validParagraphs.map { EmailParagraph(original: $0) }
    }

    private func isListItemLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("+ ") || trimmed.hasPrefix("— ") {
            return true
        }
        if let regex = try? NSRegularExpression(pattern: #"^(\d{1,3}[\.\)]|[\(\[]\d{1,3}[\)\]]|[a-zA-Z][\.\)])\s+"#) {
            let range = NSRange(location: 0, length: trimmed.utf16.count)
            if regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    private func isGreetingLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count > 60 { return false }
        let lower = trimmed.lowercased()
        let prefixes = ["hi ", "hi,", "hello ", "hello,", "dear ", "hey ", "good morning", "good afternoon", "good evening", "greetings"]
        for p in prefixes {
            if lower.hasPrefix(p) { return true }
        }
        let zhPrefixes = ["尊敬的", "您好", "各位好", "大家好", "致：", "致:"]
        for p in zhPrefixes {
            if trimmed.hasPrefix(p) { return true }
        }
        return false
    }

    private func isSignoffLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count > 50 { return false }
        let lower = trimmed.lowercased()
        let signoffs = ["best regards", "warm regards", "regards", "best,", "best.", "thanks,", "thanks.", "thank you,", "thank you.", "sincerely", "cheers", "yours faithfully", "yours sincerely"]
        for s in signoffs {
            if lower.hasPrefix(s) { return true }
        }
        let zhSignoffs = ["此致", "祝好", "顺祝商祺", "顺祝", "商祺"]
        for s in zhSignoffs {
            if trimmed.hasPrefix(s) { return true }
        }
        return false
    }

    private func isSectionHeaderLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 3 && trimmed.count <= 45 && (trimmed.hasSuffix(":") || trimmed.hasSuffix("：")) {
            return true
        }
        return false
    }

    // MARK: - 核心逐段流水线流式翻译

    /// - Parameters:
    ///   - force: 用户显式要求重翻（「重新翻译 / 刷新」）时为 true：三处缓存读全部让开。
    ///     只删 provider 那一格是不够的 —— 系统翻译失败后的回退译文存在另一格
    ///     （回退标记 / 实际引擎指纹），不跳过就会被瞬间重放回来，
    ///     「重新翻译」变成一次什么都没做的点击。
    ///   - onEffectiveEngine: 每次「本次实际用哪个引擎」确定 / 变化时回调一次（含系统翻译失败后的回退）。
    ///     缓存键必须由它决定，不能由 provider 决定，详见 `EffectiveEngineSlot`。
    ///   - onOutcome: 只在「整封降级为原文」时回调一次（正常翻译不回调）。
    ///     必须早于任何逐段回调：HUD 就是在逐段回调里写缓存的，晚一步就是「失败已落盘」。
    public func translateEmailSegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        force: Bool = false,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void,
        onEffectiveEngine: @Sendable @escaping (EffectiveTranslationEngine) -> Void = { _ in },
        onOutcome: @Sendable @escaping (TranslationOutcome) -> Void = { _ in }
    ) async throws -> EmailMessage {
        // 1. 检查 LRU 内存缓存（0ms 秒开）
        //    键含 provider / 模型指纹：换模型后同一封邮件不会再命中上一模型的旧译文
        let providerFingerprint = TranslationFingerprint(config: config)
        let providerCacheKey = Self.cacheKey(for: message, targetLang: targetLang, fingerprint: providerFingerprint)
        //    force 时这层拦截也要让开：用户点「重新翻译」就是要重新发请求，
        //    否则一次失败的演示 / 回退译文会被原地重放，看起来像点击没生效。
        if !force, let cached = MailCacheService.shared.get(key: providerCacheKey) {
            return replayCached(
                cached,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        }

        // 2. 引擎分派：用户选的 provider 未必就是这次能用的引擎
        //    系统翻译拿不到会话 / 语言对不支持、选了大模型却没填 Key，都要先降级再说
        let engine = await resolvedEngine(for: config, message: message, targetLang: targetLang)

        // 3. 先把「这次实际用哪个引擎」发布出去，再开工：
        //    HUD 的缓存写入发生在流式回调里，指纹必须在那之前就位
        let effective = EffectiveTranslationEngine(
            engine: engine,
            fingerprint: Self.fingerprint(for: engine, config: config)
        )
        onEffectiveEngine(effective)
        let cacheKey = Self.cacheKey(for: message, targetLang: targetLang, fingerprint: effective.fingerprint)

        // 4. 实际引擎与 provider 不一致时（系统翻译不可用 / 没配 Key），再按实际引擎那一格拦一次：
        //    否则每次触发都要重跑一遍（演示模式甚至会重新打字机回放一遍）
        if !force,
           effective.fingerprint != providerFingerprint,
           let cached = MailCacheService.shared.get(key: cacheKey) {
            return replayCached(
                cached,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        }

        switch engine {
        case .appleSystem:
            do {
                return try await executeSegmentStreaming(
                    engine: engine,
                    message: message,
                    targetLang: targetLang,
                    config: config,
                    cacheKey: cacheKey,
                    onParagraphChunk: onParagraphChunk,
                    onParagraphComplete: onParagraphComplete,
                    onProgressUpdate: onProgressUpdate,
                    onSummaryUpdate: onSummaryUpdate,
                    onOutcome: onOutcome
                )
            } catch {
                // 用户切走邮件不是「系统翻译失败」：取消必须原样上抛，交给调用方静默结束。
                // 把取消当成失败去回退 LLM，等于每次切换邮件都白跑一轮请求。
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }

                // 目标语言在途中被改掉时，系统翻译的会话必然作废，报出来的正是 `appleSessionUnavailable`。
                // 那不是「系统翻译不可用」：用户马上就会用新语言重翻一次，手里这份是要丢弃的。
                // 当成降级处理，等于为一次注定白跑的翻译再发一轮付费请求，提示还会指向错误的原因。
                // 判据用「当前设置」而不是某个缓存的快照：设置页写的就是 `UserDefaults` 里那一格。
                if Self.targetLanguageDrifted(requested: targetLang, current: AppSettings.currentTargetLanguage) {
                    throw CancellationError()
                }

                // 系统翻译这条路失败（抛错 / 用户取消语言包下载）统一回退 LLM / 演示。
                // 两件事必须同时换，否则回退注定静默失效：
                //   · 缓存指纹 —— 否则回退结果占住系统翻译的槽，装好语言包后也只能读到它；
                //   · 请求配置 —— 系统翻译的 profile 里没有 HTTP 端点，不换就必然 URLError(.badURL)，
                //     整封邮件会被当成「翻译完成」退化成原文并落缓存。
                let fallbackEngine = Self.resolveEngine(
                    provider: config.provider,
                    apiKey: config.apiKey,
                    appleAvailable: false
                )
                let fallbackEffective = EffectiveTranslationEngine(
                    engine: fallbackEngine,
                    fingerprint: Self.fingerprint(for: fallbackEngine, config: config)
                )
                onEffectiveEngine(fallbackEffective)
                let fallbackCacheKey = Self.cacheKey(
                    for: message,
                    targetLang: targetLang,
                    fingerprint: fallbackEffective.fingerprint
                )
                // force 时连回退那一格也不许重放：这正是「重新翻译后旧回退译文又回来了」的来路。
                if !force, let cached = MailCacheService.shared.get(key: fallbackCacheKey) {
                    return replayCached(
                        cached,
                        onParagraphComplete: onParagraphComplete,
                        onProgressUpdate: onProgressUpdate,
                        onSummaryUpdate: onSummaryUpdate
                    )
                }
                return try await executeSegmentStreaming(
                    engine: fallbackEngine,
                    message: message,
                    targetLang: targetLang,
                    config: Self.requestConfig(for: fallbackEngine, from: config),
                    cacheKey: fallbackCacheKey,
                    onParagraphChunk: onParagraphChunk,
                    onParagraphComplete: onParagraphComplete,
                    onProgressUpdate: onProgressUpdate,
                    onSummaryUpdate: onSummaryUpdate,
                    onOutcome: onOutcome
                )
            }

        case .llm, .agyCLI, .mock:
            return try await executeSegmentStreaming(
                engine: engine,
                message: message,
                targetLang: targetLang,
                config: Self.requestConfig(for: engine, from: config),
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate,
                onOutcome: onOutcome
            )
        }
    }

    /// 一次翻译的缓存键：邮件标识 + 正文 + 目标语言 + **实际产出译文的引擎**指纹
    ///
    /// 集中在一处拼键，是为了让「服务内部写缓存」与「HUD 在回调里写缓存」不会各拼一套。
    static func cacheKey(
        for message: EmailMessage,
        targetLang: TargetLanguage,
        fingerprint: TranslationFingerprint
    ) -> String {
        MailCacheService.makeCacheKey(
            mailId: message.id,
            content: message.rawContent,
            targetLang: targetLang,
            fingerprint: fingerprint
        )
    }

    /// 兼容老接口
    public func translateEmailProgressive(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        onParagraphUpdate: @Sendable @escaping (Int, String) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        try await translateEmailSegmentStreaming(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphChunk: { _, _ in },
            onParagraphComplete: onParagraphUpdate,
            onProgressUpdate: { _, _ in },
            onSummaryUpdate: onSummaryUpdate
        )
    }

    public func translateEmail(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> EmailMessage {
        try await translateEmailProgressive(
            message: message,
            targetLang: targetLang,
            config: config,
            onParagraphUpdate: { _, _ in },
            onSummaryUpdate: { _, _, _ in }
        )
    }

    // MARK: - 引擎解析与分派

    /// 结合 provider 与「系统翻译是否可用」决定本次实际使用的引擎
    ///
    /// 纯函数：`appleAvailable` 由调用方算好后传进来（系统翻译要拿会话、要问框架，只有这么算得准），
    /// 于是「用户选了什么 → 这次到底用什么」这条判定可以在没有语言包、没有网络的机器上逐条钉死。
    public static func resolveEngine(
        provider: TranslationProvider,
        apiKey: String,
        appleAvailable: Bool
    ) -> TranslationEngine {
        switch provider {
        case .appleSystem:
            // 系统翻译拿不到会话 / 语言对不支持时，按「有没有 API Key」退到 LLM 或演示模式，
            // 与下面大模型 provider 的降级规则完全一致：不让用户因为选了系统翻译就彻底没有译文。
            guard appleAvailable else {
                return hasAPIKey(apiKey) ? .llm : .mock
            }
            return .appleSystem
        case .agyCLI:
            return .agyCLI
        case .mock:
            return .mock
        case .deepseek, .openai, .custom:
            return hasAPIKey(apiKey) ? .llm : .mock
        }
    }

    /// API Key 是否真的填了（只有空白字符不算）
    static func hasAPIKey(_ apiKey: String) -> Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 系统翻译回退到 LLM 时用的模型标识（见 `fingerprint(for:config:)`）
    static let appleFallbackModelMarker = "system-on-device+llm-fallback"

    /// 引擎 → 缓存指纹
    ///
    /// 指纹里的 provider 必须是**实际产出译文**的引擎。系统翻译失败后回退 LLM 时如果不换指纹，
    /// 回退结果会写进系统翻译那一格缓存：用户装好语言包也不会再试系统翻译，永远读到回退那份译文。
    public static func fingerprint(
        for engine: TranslationEngine,
        config: TranslationConfig
    ) -> TranslationFingerprint {
        switch engine {
        case .appleSystem:
            return TranslationFingerprint(
                provider: .appleSystem,
                model: TranslationProvider.appleSystem.defaultModel
            )
        case .agyCLI:
            return TranslationFingerprint(provider: .agyCLI, model: config.modelName)
        case .mock:
            return TranslationFingerprint(provider: .mock, model: TranslationProvider.mock.defaultModel)
        case .llm:
            // 从 .appleSystem 回退过来时 config 里的 provider / modelName 仍是系统翻译的，
            // 直接照抄就与大模型自己那一格撞键；显式打上回退标记，两边互不覆盖。
            guard config.provider != .appleSystem else {
                return TranslationFingerprint(provider: .appleSystem, model: appleFallbackModelMarker)
            }
            return TranslationFingerprint(config: config)
        }
    }
    /// 某个引擎真正发请求时要用的配置
    ///
    /// 只有「系统翻译失败回退到大模型」这一条需要换：`.appleSystem` 的 `apiEndpoint` 按定义是空串
    /// （本机完成，没有可填的 HTTP 端点），`LLMClient.chatCompletionsURL(from: "", provider: .appleSystem)`
    /// 必然返回 nil，请求会以 `URLError(.badURL)` 失败，整封邮件静默退化成原文。
    /// 换的只是**发请求**用的 provider / 端点 / 模型；缓存指纹仍按用户所选 provider 算
    /// （见 `fingerprint(for:config:)` 的回退标记）——两者刻意分开。
    public static func requestConfig(
        for engine: TranslationEngine,
        from config: TranslationConfig
    ) -> TranslationConfig {
        switch engine {
        case .appleSystem, .agyCLI, .mock:
            return config
        case .llm:
            guard config.provider == .appleSystem else { return config }
            // 调用方没带档案时的兜底：DeepSeek 官方端点，至少能拼出一个合法 URL，
            // 不会因为「没给档案」又退回到 `URLError(.badURL)` 那条老路。
            let profile = config.llmFallback ?? LLMFallbackProfile(
                provider: .deepseek,
                endpoint: TranslationProvider.deepseek.defaultBaseURL,
                model: TranslationProvider.deepseek.defaultModel
            )
            return TranslationConfig(
                provider: profile.provider,
                apiEndpoint: profile.endpoint,
                apiKey: config.apiKey,
                modelName: profile.model,
                agyPath: config.agyPath,
                llmFallback: config.llmFallback
            )
        }
    }

    /// 实际用的引擎与用户所选不一致时，给界面一句话说明
    ///
    /// 为什么要说：修掉「回退发不出请求」之后，回退路径才真的会产出译文 —— 用户选了离线翻译，
    /// 有可能在不知情的情况下被计费。这句话把「本该离线」与「实际在用谁」直接摊开。
    public static func engineNotice(
        provider: TranslationProvider,
        engine: TranslationEngine,
        fallbackProvider: TranslationProvider?
    ) -> String? {
        switch (provider, engine) {
        case (.appleSystem, .llm):
            let name = fallbackProvider?.displayShortName ?? TranslationProvider.deepseek.displayShortName
            return "系统翻译不可用，已回退到 \(name)"
        case (.appleSystem, .mock):
            return "系统翻译不可用，已回退到演示模式"
        case (.deepseek, .mock), (.openai, .mock), (.custom, .mock):
            return "未配置 API Key，已回退到演示模式"
        default:
            return nil
        }
    }

    /// 请求的目标语言与**当前**设置是否已经不一致
    ///
    /// 用户改目标语言会让系统翻译的会话作废（`AppDelegate` 换宿主视图），于是正在飞的那次翻译
    /// 以 `appleSessionUnavailable` 失败。那并不是「系统翻译不可用」：用户马上就会用新语言重翻一次，
    /// 手里这份是要丢弃的。当成降级处理，等于为一次注定白跑的翻译再发一轮付费请求，
    /// 还会把提示引到「系统翻译不可用」这个错误的原因上。
    ///
    /// 拿纯函数做判定，是为了能在没有语言包、没有网络的机器上把两个分支都钉死。
    public static func targetLanguageDrifted(
        requested: TargetLanguage,
        current: TargetLanguage
    ) -> Bool {
        requested != current
    }

    /// 按 `TypewriterPlan` 的节奏回放一段文本，并在每一块之前响应取消
    ///
    /// 四条通道（系统翻译 / 大模型 / AGy / 演示）共用这一份，原因有两个：
    /// 1. 回放时长必须封顶：逐字 10~12ms 时一段 3000 字要打 30~36 秒，
    ///    而演示模式正是「选了系统翻译但没装语言包 / 没配 Key」的落点，
    ///    长邮件能把浮窗拖住几分钟；
    /// 2. 取消必须能在回放中途生效：原来的 `try? await Task.sleep` 把取消错误吞掉了，
    ///    用户切走邮件后回放还在继续，末尾还把这份结果写进缓存。
    ///
    /// 切块不丢字、不改顺序：`chunks` 拼接回去与入参逐字符一致。
    public static func replayTypewriter(
        _ text: String,
        onChunk: (String) -> Void
    ) async throws {
        let plan = TypewriterPlan.make(characterCount: text.count)
        for chunk in plan.chunks(of: text) {
            try Task.checkCancellation()
            try? await Task.sleep(nanoseconds: plan.delayNanos)
            onChunk(chunk)
        }
    }

    /// 把被吞掉的批量失败写进系统日志
    ///
    /// 降级那条 `catch` 只把译文换成原文，错误对象原本被整个丢掉：线上用户只看到「失败，
    /// 已显示原文」，而 401 / 429 / 超时 / 结构不对在排障时是完全不同的四个故事。
    private static func logDegradedBatch(_ error: Error, config: TranslationConfig, paragraphCount: Int) {
        NSLog(
            "[MailTranslatorHUD] 段落批量翻译失败，整封降级为原文：provider=%@ model=%@ paragraphs=%d error=%@",
            config.provider.rawValue,
            config.modelName,
            paragraphCount,
            String(describing: error)
        )
    }

    /// 用 NaturalLanguage 猜原文语言，供系统翻译的可用性探测使用
    ///
    /// 猜不出来（空文本 / 无文字内容）就返回 nil：宁可判「系统翻译不可用」去回退 LLM，
    /// 也不要拿一个瞎猜的语言对去请求语言包。
    static func detectedSourceLanguage(for text: String) -> Locale.Language? {
        let sample = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !sample.isEmpty else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let dominant = recognizer.dominantLanguage else { return nil }
        return Locale.Language(identifier: dominant.rawValue)
    }

    /// 系统翻译当前能不能直接用
    ///
    /// 两步判断，顺序有讲究：
    /// 1. 会话宿主里已经有目标语言一致的会话 —— 那就是能直接用，不必再问框架（省一次异步探测）；
    /// 2. 还没有会话（宿主视图刚装载 / 刚切目标语言）—— 问 `LanguageAvailability` 这对语言支不支持。
    ///    语言包缺失（`.supported`）必须判不可用：本 App 的隐藏宿主弹不出下载同意 UI，
    ///    `translations(from:)` 会永久挂住。
    static func appleSystemAvailable(for targetLang: TargetLanguage, content: String) async -> Bool {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            let expectedLocale = AppleTranslationService.locale(for: targetLang)
            // ① 已有会话且语言一致 → 直接可用，不必再问框架（省一次异步探测）
            if let session = await AppleTranslationSessionStore.shared.current(),
               Self.sessionMatchesTarget(session, targetLang) {
                return true
            }

            // ② 会话不存在 / 语言不一致（宿主刚换目标语言）→ 继续问框架。
            //    这里绝不能 `return false`：语言一变会话必然不匹配，带旧逻辑就会立刻判不可用并
            //    直接跳到 LLM，宿主视图新会话的 600ms 等待（`waitForSessionLeaseMatchingTarget`）
            //    永远不会被走一遍 —— 「改完语言马上按 ⌥+T」就必然拿到一份降级译文。
            guard let source = detectedSourceLanguage(for: content) else { return false }
            let status = await LanguageAvailability().status(from: source, to: expectedLocale)
            return AppleTranslationService.isSupportedStatus(AppleTranslationAvailability.from(status))
        }
        #endif
        return false
    }

    /// 本次真正使用的引擎（含系统翻译的异步探测）
    private func resolvedEngine(
        for config: TranslationConfig,
        message: EmailMessage,
        targetLang: TargetLanguage
    ) async -> TranslationEngine {
        // 只有 .appleSystem 需要探测成本，其余 provider 的判定是纯函数
        var appleAvailable = false
        if config.provider == .appleSystem {
            appleAvailable = await Self.appleSystemAvailable(for: targetLang, content: message.rawContent)
        }
        return Self.resolveEngine(provider: config.provider, apiKey: config.apiKey, appleAvailable: appleAvailable)
    }

    /// 按引擎执行流式管线（系统翻译也在内，保持 switch 穷尽：引擎枚举只此一处展开）
    private func executeSegmentStreaming(
        engine: TranslationEngine,
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void,
        onOutcome: @Sendable @escaping (TranslationOutcome) -> Void
    ) async throws -> EmailMessage {
        switch engine {
        case .mock:
            return try await executeMockSegmentStreaming(
                message: message,
                targetLang: targetLang,
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        case .agyCLI:
            return try await executeAGySegmentStreaming(
                message: message,
                targetLang: targetLang,
                config: config,
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate
            )
        case .llm:
            return try await executeAPISegmentStreaming(
                message: message,
                targetLang: targetLang,
                config: config,
                cacheKey: cacheKey,
                onParagraphChunk: onParagraphChunk,
                onParagraphComplete: onParagraphComplete,
                onProgressUpdate: onProgressUpdate,
                onSummaryUpdate: onSummaryUpdate,
                onOutcome: onOutcome
            )
        case .appleSystem:
            #if canImport(Translation)
            if #available(macOS 15.0, *) {
                return try await executeAppleSegmentStreaming(
                    message: message,
                    targetLang: targetLang,
                    cacheKey: cacheKey,
                    onParagraphChunk: onParagraphChunk,
                    onParagraphComplete: onParagraphComplete,
                    onProgressUpdate: onProgressUpdate,
                    onSummaryUpdate: onSummaryUpdate
                )
            }
            #endif
            // 当前 SDK 编译不出 Translation 框架时，`resolvedEngine` 不会给出 `.appleSystem`；
            // 这条分支只为保持 switch 穷尽，真走到这里就是一次可解释的降级。
            throw TranslationEngineError.appleSystemUnavailable
        }
    }

    /// 缓存命中时按既有顺序回放回调（逐段完成 → 进度 → 摘要），不发起任何网络/系统调用
    private func replayCached(
        _ cached: EmailMessage,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) -> EmailMessage {
        for (index, para) in cached.paragraphs.enumerated() {
            if let trans = para.translated {
                onParagraphComplete(index, trans)
            }
        }
        onProgressUpdate(cached.paragraphs.count, cached.paragraphs.count)
        onSummaryUpdate(cached.summary, cached.actionItems, cached.replySuggestions)
        return cached
    }


    // MARK: - 大模型逐段流式流水线执行

    private func executeAPISegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void,
        onOutcome: @Sendable @escaping (TranslationOutcome) -> Void
    ) async throws -> EmailMessage {
        var updatedMessage = message
        let totalCount = message.paragraphs.count

        // 后台并发启动摘要与建议提炼任务（不阻塞正文出字）
        let summaryTask = Task { () -> (String?, [String], [ReplySuggestion]) in
            do {
                return try await self.requestSummaryAndSuggestions(
                    message: message,
                    targetLang: targetLang,
                    config: config
                )
            } catch {
                return (nil, [], [])
            }
        }

        // ⚡️ 核心：段落批量通道 (Batch Pipeline)
        // 14 段邮件不再发 14 个并发请求，而是每 6 段一批，ceil(14/6)=3 个请求：
        // 既避开 provider 的并发限流，也把「N 次模型冷启动」压成 3 次。
        // 批内段号必须一一对应，由 BatchTranslation.alignedTexts 校验；任一批不可用即整体回退原文。
        let translatedTexts: [String]
        // 这一次是不是「整封降级为原文」：它决定了要不要发 `onOutcome`，以及能不能落缓存
        var isDegraded = false
        do {
            translatedTexts = try await BatchTranslation.translate(
                paragraphs: message.paragraphs.map(\.original),
                targetLang: targetLang,
                client: LLMClient(config: config)
            )
        } catch {
            // 用户切走邮件不是「批失败」：取消必须原样上抛，由调用方静默结束。
            // 若把取消也当成失败回退原文，整封邮件会把「原文」当译文写进缓存，
            // 下次命中缓存就永远不再翻译（译文与原文逐字节相同）。
            // 注意：URLSession 取消时抛的是 URLError(.cancelled) 而不是 CancellationError，
            // 所以这里只能靠 Task.isCancelled 判定，不能按错误类型判定。
            if Task.isCancelled { throw CancellationError() }

            // 与原有逐段 catch 的语义一致：真正拿不到译文的段落回退为原文。
            // 半译半原文会让双语对照错位，所以整批失败即整封回退。
            // 但「整封回退」不能默默发生：它必须被报成一种结果，而不是被当成 TranslationSuccess。
            Self.logDegradedBatch(error, config: config, paragraphCount: totalCount)
            isDegraded = true
            translatedTexts = message.paragraphs.map(\.original)
        }

        // 降级必须在回放**之前**报出去：HUD 的缓存写入就在 `onParagraphComplete` 里，
        // 晚一步就是「失败已落盘」，而这份「译文」与原文逐字节相同，重开邮件就是 0ms 命中。
        if isDegraded {
            onOutcome(.degradedToOriginal(notice: TranslationOutcome.degradedToOriginalNotice))
        }

        // 展现层：译文已一次性批量就绪，这里只负责按顺序丝滑打字涌现
        for index in 0..<totalCount {
            // 回放开始前先看取消：取消后继续回放会把正文一段段推给已经切走的界面，
            // 并在末尾把“回退的原文”当成译文写进缓存（与系统翻译通道同一条不变量）
            try Task.checkCancellation()
            onProgressUpdate(index + 1, totalCount)
            let transText = index < translatedTexts.count
                ? translatedTexts[index]
                : updatedMessage.paragraphs[index].original

            // 按块平滑打字流出（10ms/块，单段最多 150 块 = 1.5 秒）。
            // 逐字 10ms 时一段 3000 字要打 30 秒，整封长邮件能拖到几分钟；切块后节奏封顶，
            // 短段落仍逐字涌现。切块不丢字、不改顺序，回放拼接回去与 `transText` 逐字符一致。
            // 按块平滑打字流出（单段最多 150 块 ≈ 1.5 秒），块粒度可取消。
            try await Self.replayTypewriter(transText) { chunk in
                onParagraphChunk(index, chunk)
            }

            updatedMessage.paragraphs[index].translated = transText
            updatedMessage.paragraphs[index].isLoading = false
            onParagraphComplete(index, transText)

            // 每段打完留存 60ms 节奏间隔
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        // 等待后台摘要完成
        let (summary, actions, suggestions) = await summaryTask.value
        updatedMessage.summary = summary
        updatedMessage.actionItems = actions
        updatedMessage.replySuggestions = suggestions
        updatedMessage.isSummaryLoading = false

        onSummaryUpdate(summary, actions, suggestions)

        // 途中被取消时同样不落缓存：此时消息里可能就是「回退的原文」，
        // 一旦持久化，用户重开这封邮件就是 0ms 缓存命中，翻译永远不再发生。
        try Task.checkCancellation()
        // 降级时一个字都没翻：这份「译文」与原文逐字节相同，写进缓存就是永远不再翻译。
        // 写不写缓存是这里唯一能约束的地方 —— 回调已经发出去了，HUD 那边的抑制只能治界面。
        if !isDegraded {
            MailCacheService.shared.set(key: cacheKey, message: updatedMessage, targetLang: targetLang)
        }
        return updatedMessage
    }

    // MARK: - 系统翻译逐段流式流水线执行

    #if canImport(Translation)
    /// 会话是否就是本次请求要的那个
    ///
    /// 会话的目标语言由 `.translationTask` 决定，`AppleTranslationService.translate(_:target:session:)`
    /// 的 `target` 参数改不了它。拿一个目标语言不一致的会话去翻，产出的会是另一种语言的译文而不会报错，
    /// 所以「会话语言 == 本次请求语言」这道校验必须在调用点就做完。
    /// 会话没报出目标语言（nil）时按可用处理：校验不了就别凭空拦截。
    @available(macOS 15.0, *)
    static func sessionMatchesTarget(_ session: TranslationSession, _ targetLang: TargetLanguage) -> Bool {
        session.targetLanguage.map { $0 == AppleTranslationService.locale(for: targetLang) } ?? true
    }

    /// 取一个与本次目标语言一致的会话租约（含它所属的代）；最多等 600ms
    ///
    /// 返回租约而不是裸 session：调用方必须能随时把「手上的这一代会话」拿回去校验（`ensureSessionUsable`）。
    /// 为什么要等：宿主视图刚换目标语言时，新会话要几十毫秒才由 `.translationTask` 交出来。
    /// 一拿不到就降级，用户“改完语言马上按 ⌥+T”就会拿到一份降级译文（没配 Key 时甚至是演示文案）。
    /// 但等待必须有上限：真拿不到会话的机器（旧系统 / 宿主视图没起来）不该让每次翻译都白等更久。
    @available(macOS 15.0, *)
    static func waitForSessionLeaseMatchingTarget(
        _ targetLang: TargetLanguage,
        maxAttempts: Int = 10,
        intervalNanos: UInt64 = 60_000_000
    ) async -> AppleSessionLease? {
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            if let lease = await AppleTranslationSessionStore.shared.currentLease(),
               sessionMatchesTarget(lease.session, targetLang) {
                return lease
            }
            // 最后一次不再睡：等不到就是等不到
            if attempt < attempts - 1 {
                try? await Task.sleep(nanoseconds: intervalNanos)
            }
        }
        return nil
    }

    /// 每次真正使用会话**之前**都要过这道关
    ///
    /// 会话可能在两次使用之间被顶掉：用户改了目标语言（宿主视图重建）、或宿主视图被换掉。
    /// 那时再 `session.translations(...)` 就是 Apple 的 `fatalError`：
    /// "Attempted to use TranslationSession after the view it was attached to has disappeared"。
    /// 所以“会话是哪一代”与“任务还在不在跑”两件事必须在调用前重新确认，而不是只在取会话时看一眼。
    @available(macOS 15.0, *)
    static func ensureSessionUsable(
        _ lease: AppleSessionLease,
        for targetLang: TargetLanguage
    ) async throws {
        guard sessionMatchesTarget(lease.session, targetLang),
              await AppleTranslationSessionStore.shared.isValid(lease) else {
            throw TranslationEngineError.appleSessionUnavailable
        }
    }

    /// 系统翻译的流式管线：与大模型通道同构（整批取译文 → 按块打字机回放 → 落缓存）
    ///
    /// 与大模型通道的差异只有两处，都是离线引擎的固有约束：
    /// 1. 摘要与回复建议产不出来：明确回调空结果并结束「生成中」态，不要让界面永远转圈；
    /// 2. 没有网络请求可以取消：会话本身就是从宿主视图借来的，不缓存、不重建，用完即弃。
    @available(macOS 15.0, *)
    private func executeAppleSegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        var updated = message
        let totalCount = message.paragraphs.count

        // 取消检查放在第一次使用会话之前：用户切走邮件后，没有任何理由再去碰一个即将失效的会话。
        // `Task.isCancelled` 与 `checkCancellation` 都用：前者盖住被取消后仍在 await 中返回的情形。
        if Task.isCancelled { throw CancellationError() }
        try Task.checkCancellation()

        // 会话只能从宿主视图借，且必须就是本次目标语言那个：拿不到就是「这一次用不了系统翻译」，抛错交给上层回退
        guard let lease = await Self.waitForSessionLeaseMatchingTarget(targetLang) else {
            throw TranslationEngineError.appleSessionUnavailable
        }

        // 与大模型批量通道同一分块规则（每批 ≤6 段）：长邮件拆成几次系统调用，
        // 任一批抛错即整封回退，半译半原文会让双语对照错位。
        var translatedTexts: [String] = []
        translatedTexts.reserveCapacity(totalCount)
        for chunk in BatchTranslation.chunked(message.paragraphs.map(\.original)) {
            // 每一批之前：先看任务还在不在跑，再确认会话还是不是刚才那一代。
            // 两者少一个，就会在取消 / 重装会话的瞬间拿失效会话去翻（崩溃）或白翻一批。
            try Task.checkCancellation()
            try await Self.ensureSessionUsable(lease, for: targetLang)
            let texts = try await AppleTranslationService().translate(chunk, target: targetLang, session: lease.session)
            translatedTexts.append(contentsOf: texts)
        }

        // 离线系统翻译产不出摘要与回复建议：清空并结束「生成中」态
        updated.summary = nil
        updated.actionItems = []
        updated.replySuggestions = []
        updated.isSummaryLoading = false

        // 展现层：与大模型通道一致，按块平滑打字涌现（单段最多 150 块 ≈ 1.5 秒）
        for index in 0..<totalCount {
            // 回放期间同样要能被取消：取消后继续打字机回放，会把译文一段段吐给已经切走的界面，
            // 并在末尾把「半截结果」写进缓存（Task 3 修过同一类问题）。
            try Task.checkCancellation()
            onProgressUpdate(index + 1, totalCount)
            let transText = index < translatedTexts.count
                ? translatedTexts[index]
                : updated.paragraphs[index].original

            // 按块平滑打字涌现（单段最多 150 块 ≈ 1.5 秒），块粒度可取消。
            // 与大模型 / 离线通道共用同一份节奏与取消语义（`replayTypewriter`）。
            try await Self.replayTypewriter(transText) { chunk in
                onParagraphChunk(index, chunk)
            }

            updated.paragraphs[index].translated = transText
            updated.paragraphs[index].isLoading = false
            onParagraphComplete(index, transText)

            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        // 摘要回调放在段落之后：与大模型通道的回调顺序保持一致
        onSummaryUpdate(nil, [], [])

        // 途中被取消时同样不落缓存（与大模型通道同一条理由：回退的原文不能被持久化）
        try Task.checkCancellation()
        MailCacheService.shared.set(key: cacheKey, message: updated, targetLang: targetLang)
        return updated
    }
    #endif


    /// 单段极速获取：直接发送轻量 prompt，获取纯净翻译文本
    ///
    /// 当前无调用点：正文改由 `BatchTranslation` 的段落批量通道产出，本方法仅保留待后续清理。
    private func fetchSingleParagraphTranslation(
        text: String,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }

        var endpoint = config.apiEndpoint.trimmingCharacters(in: .whitespaces)
        if endpoint.isEmpty {
            endpoint = config.provider.defaultBaseURL
        }
        if endpoint.hasSuffix("/") {
            endpoint = String(endpoint.dropLast())
        }
        if !endpoint.hasSuffix("/chat/completions") {
            endpoint += "/chat/completions"
        }

        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let systemPrompt = """
        你是一个精准高效的商务邮件翻译引擎。
        请将输入的内容直接翻译为【\(targetLang.displayName)】。
        【要求】：仅输出翻译后的文字本身，严禁输出任何前后缀解释、问候或多余标记。
        """

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "temperature": 0.2
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (data, response) = try await customSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "TranslationService", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "单段并发 API 异常 (\(httpResponse.statusCode))"])
        }

        struct FastChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        if let decoded = try? JSONDecoder().decode(FastChatResponse.self, from: data),
           let content = decoded.choices.first?.message.content {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return ""
    }

    /// 单段极速流式翻译：Prompt 极小，TTFT 低至 200~400ms，文字逐字流式打字机涌出
    private func streamSingleParagraph(
        text: String,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        onChunk: @Sendable @escaping (String) -> Void
    ) async throws -> String {
        var endpoint = config.apiEndpoint.trimmingCharacters(in: .whitespaces)
        if endpoint.hasSuffix("/") {
            endpoint = String(endpoint.dropLast())
        }
        if !endpoint.hasSuffix("/chat/completions") {
            endpoint += "/chat/completions"
        }

        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 45

        let systemPrompt = """
        你是一个精准高效的商务邮件翻译引擎。
        请将输入的内容直接翻译为【\(targetLang.displayName)】。
        【要求】：仅输出翻译后的文字本身，严禁输出任何前后缀解释、问候或多余标记。
        """

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "temperature": 0.2,
            "stream": true
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (asyncBytes, response) = try await customSession.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "TranslationService", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "单段流式 API 异常 (\(httpResponse.statusCode))"])
        }

        var fullResult = ""
        for try await line in asyncBytes.lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let dataStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if dataStr == "[DONE]" { break }

            guard let jsonData = dataStr.data(using: .utf8),
                  let chunk = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let choices = chunk["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else {
                continue
            }

            fullResult += content
            onChunk(content)
        }

        return fullResult.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 阶段 2：轻量提炼摘要与回复建议 (快速返回 ~200 tokens)
    public func requestSummaryAndSuggestions(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) async throws -> (summary: String?, actionItems: [String], suggestions: [ReplySuggestion]) {
        var endpoint = config.apiEndpoint.trimmingCharacters(in: .whitespaces)
        if endpoint.isEmpty {
            endpoint = config.provider.defaultBaseURL
        }
        if endpoint.hasSuffix("/") {
            endpoint = String(endpoint.dropLast())
        }
        if !endpoint.hasSuffix("/chat/completions") {
            endpoint += "/chat/completions"
        }

        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 45

        let systemPrompt = """
        你是一个最高级别的邮件沟通分析助理。
        请根据邮件内容生成结构化摘要与智能回复建议。请直接输出合法的 JSON 对象，无需多余文字：
        {
          "summary": "一句话核心速览（目标语言：\(targetLang.displayName)）",
          "actionItems": ["待办项1", "待办项2"],
          "replySuggestions": [
            {"tone": "积极同意 / 推进", "text": "回复草稿1..."},
            {"tone": "委婉推辞 / 暂缓", "text": "回复草稿2..."},
            {"tone": "请求澄清 / 细节", "text": "回复草稿3..."}
          ]
        }
        回复草稿请使用适合发送给原作者的语言（若原文为英语则草稿用专业地道英文）。
        """

        let promptContent = """
        发件人: \(message.sender)
        主题: \(message.subject)
        邮件正文节选:
        \(message.paragraphs.prefix(6).map { $0.original }.joined(separator: "\n\n"))
        """

        let bodyPayload: [String: Any] = [
            "model": config.modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": promptContent]
            ],
            "temperature": 0.2,
            "response_format": ["type": "json_object"]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyPayload)

        let (data, response) = try await customSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            return (nil, [], [])
        }

        struct FastSummaryResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        guard let decoded = try? JSONDecoder().decode(FastSummaryResponse.self, from: data),
              let contentString = decoded.choices.first?.message.content else {
            return (nil, [], [])
        }

        struct ParsedSummary: Decodable {
            let summary: String?
            let actionItems: [String]?
            struct Suggestion: Decodable {
                let tone: String
                let text: String
            }
            let replySuggestions: [Suggestion]?
        }

        let cleanJSON = Self.extractJSONString(from: contentString)
        guard let innerData = cleanJSON.data(using: .utf8),
              let result = try? JSONDecoder().decode(ParsedSummary.self, from: innerData) else {
            return (nil, [], [])
        }

        let suggestions = (result.replySuggestions ?? []).map {
            ReplySuggestion(tone: $0.tone, text: $0.text)
        }

        return (result.summary, result.actionItems ?? [], suggestions)
    }

    // MARK: - Mock 与 AGy 模式

    private func executeMockSegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        var updated = message
        let totalCount = message.paragraphs.count

        for i in 0..<totalCount {
            // 与在线通道同一条不变量：回放期间每一块都要能被打断，
            // 否则取消后仍把结果一段段推给已经切走的界面，并在末尾写进缓存。
            try Task.checkCancellation()
            onProgressUpdate(i + 1, totalCount)
            let orig = updated.paragraphs[i].original
            let prefix = "[译文 - \(targetLang.displayName)] "
            let fullTrans = prefix + orig

            // 模拟平滑打字机流式输出：与大模型 / 系统翻译通道共用 `TypewriterPlan` 的封顶节奏。
            // 原本是 12ms/字，一段 3000 字要打 36 秒；而演示模式正是「选了系统翻译但没语言包、
            // 也没配 Key」的落点，长邮件能把浮窗拖住几分钟。
            try await Self.replayTypewriter(fullTrans) { chunk in
                onParagraphChunk(i, chunk)
            }

            updated.paragraphs[i].translated = fullTrans
            updated.paragraphs[i].isLoading = false
            onParagraphComplete(i, fullTrans)
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        updated.summary = "【演示模式】此邮件主要讨论了关于「\(message.subject)」的业务协作与进度同步，未发现紧急阻碍。"
        updated.actionItems = [
            "确认邮件中提及的方案排期与交付物规格",
            "在本周五下午 5:00 前答复发件人"
        ]
        updated.replySuggestions = [
            ReplySuggestion(
                tone: "积极接受 (Accept)",
                text: "Hi \(message.sender.components(separatedBy: "<").first ?? "there"),\n\nThank you for reaching out regarding \(message.subject). I have reviewed the details and everything looks good on my end. Let's proceed as planned.\n\nBest regards,"
            ),
            ReplySuggestion(
                tone: "索取细节 (Request Details)",
                text: "Hi \(message.sender.components(separatedBy: "<").first ?? "there"),\n\nThanks for the update. Could you please clarify a few more details regarding the deliverables before we finalize? Appreciate your support.\n\nBest regards,"
            ),
            ReplySuggestion(
                tone: "委婉推辞 (Decline / Postpone)",
                text: "Hi \(message.sender.components(separatedBy: "<").first ?? "there"),\n\nThank you for the note. Currently our schedule is fully committed, but I will review this again next week and follow up.\n\nBest regards,"
            )
        ]
        updated.isSummaryLoading = false

        onSummaryUpdate(updated.summary, updated.actionItems, updated.replySuggestions)
        // 上一步回放里已经逐块看过取消位；这里再确认一次，避免取消后仍把结果写进缓存
        try Task.checkCancellation()
        MailCacheService.shared.set(key: cacheKey, message: updated, targetLang: targetLang)
        return updated
    }

    private func executeAGySegmentStreaming(
        message: EmailMessage,
        targetLang: TargetLanguage,
        config: TranslationConfig,
        cacheKey: String,
        onParagraphChunk: @Sendable @escaping (Int, String) -> Void,
        onParagraphComplete: @Sendable @escaping (Int, String) -> Void,
        onProgressUpdate: @Sendable @escaping (Int, Int) -> Void,
        onSummaryUpdate: @Sendable @escaping (String?, [String], [ReplySuggestion]) -> Void
    ) async throws -> EmailMessage {
        var updated = message
        let totalCount = message.paragraphs.count

        let systemPrompt = """
        你是一个精准高效的商务邮件逐段翻译引擎。
        请将输入的邮件段落翻译为【\(targetLang.displayName)】。每一段翻译前标注 [P1]、[P2]...，严格 1:1 对齐，不要输出任何多余废话。
        """

        var formattedInput = ""
        for (i, p) in message.paragraphs.enumerated() {
            formattedInput += "[P\(i + 1)]\n\(p.original)\n\n"
        }

        let fullPrompt = "\(systemPrompt)\n\n\(formattedInput)"
        let rawOutput = try await executeAGyCommand(
            prompt: fullPrompt,
            model: config.modelName.isEmpty ? nil : config.modelName,
            customExecutable: config.agyPath.isEmpty ? nil : config.agyPath
        )

        let tagRegex = try NSRegularExpression(pattern: #"\[P(\d+)\]"#)
        let nsString = rawOutput as NSString
        let matches = tagRegex.matches(in: rawOutput, options: [], range: NSRange(location: 0, length: nsString.length))

        var parsedParagraphs: [Int: String] = [:]
        for i in 0..<matches.count {
            let cur = matches[i]
            let pNum = Int(nsString.substring(with: cur.range(at: 1))) ?? (i + 1)
            let pIdx = pNum - 1
            guard pIdx < totalCount else { continue }

            let endLoc = (i + 1 < matches.count) ? matches[i + 1].range.lowerBound : nsString.length
            let length = endLoc - cur.range.upperBound
            if length > 0 {
                let trans = nsString.substring(with: NSRange(location: cur.range.upperBound, length: length)).trimmingCharacters(in: .whitespacesAndNewlines)
                parsedParagraphs[pIdx] = trans
            }
        }

        // 核心：严格一段一段推进，文字一段一段如打字机涌出！
        for i in 0..<totalCount {
            // 回放里每一块都可取消（与演示 / 在线通道同一份语义）
            try Task.checkCancellation()
            onProgressUpdate(i + 1, totalCount)
            let transText = parsedParagraphs[i] ?? updated.paragraphs[i].original

            // 平滑打字流出：原本是 10ms/字，一段 3000 字要打 30 秒。
            // 切块后节奏封顶 1.5 秒，且取消在块粒度生效。
            try await Self.replayTypewriter(transText) { chunk in
                onParagraphChunk(i, chunk)
            }

            updated.paragraphs[i].translated = transText
            updated.paragraphs[i].isLoading = false
            onParagraphComplete(i, transText)

            // 每段打完后停顿 80ms，节奏清晰可读
            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        let summaryPrompt = """
        请根据以下邮件生成 JSON 格式摘要与回复建议：
        发件人: \(message.sender)
        主题: \(message.subject)
        正文: \(message.paragraphs.prefix(4).map { $0.original }.joined(separator: "\n"))

        输出格式:
        {"summary": "...", "actionItems": [...], "replySuggestions": [{"tone": "...", "text": "..."}]}
        """
        if let summaryOut = try? await executeAGyCommand(
            prompt: summaryPrompt,
            model: config.modelName.isEmpty ? nil : config.modelName,
            customExecutable: config.agyPath.isEmpty ? nil : config.agyPath
        ) {
            let clean = Self.extractJSONString(from: summaryOut)
            if let data = clean.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                updated.summary = json["summary"] as? String
                updated.actionItems = (json["actionItems"] as? [String]) ?? []
                if let rawSugg = json["replySuggestions"] as? [[String: String]] {
                    updated.replySuggestions = rawSugg.compactMap {
                        guard let tone = $0["tone"], let text = $0["text"] else { return nil }
                        return ReplySuggestion(tone: tone, text: text)
                    }
                }
                onSummaryUpdate(updated.summary, updated.actionItems, updated.replySuggestions)
            }
        }

        try Task.checkCancellation()
        MailCacheService.shared.set(key: cacheKey, message: updated, targetLang: targetLang)
        return updated
    }

    private static func extractJSONString(from rawText: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let startRange = trimmed.range(of: "```json"),
           let endRange = trimmed.range(of: "```", range: startRange.upperBound..<trimmed.endIndex) {
            return trimmed[startRange.upperBound..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let startRange = trimmed.range(of: "```"),
                  let endRange = trimmed.range(of: "```", range: startRange.upperBound..<trimmed.endIndex) {
            return trimmed[startRange.upperBound..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let firstBrace = trimmed.firstIndex(of: "{"),
           let lastBrace = trimmed.lastIndex(of: "}"),
           firstBrace < lastBrace {
            return String(trimmed[firstBrace...lastBrace])
        }
        return trimmed
    }

    public func executeAGyCommand(
        prompt: String,
        model: String?,
        customExecutable: String?
    ) async throws -> String {
        let fileManager = FileManager.default
        let executablePath: String

        if let custom = customExecutable, !custom.trimmingCharacters(in: .whitespaces).isEmpty {
            executablePath = (custom as NSString).expandingTildeInPath
        } else if let detected = AppSettings.detectLocalAGyPath() {
            executablePath = detected
        } else {
            executablePath = "agy"
        }

        if executablePath != "agy" && !fileManager.isExecutableFile(atPath: executablePath) {
            throw NSError(
                domain: "TranslationService",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "在路径 '\(executablePath)' 未找到可执行的 agy CLI 工具，请检查安装或偏好设置中的路径。"]
            )
        }

        var arguments = [
            "-p", prompt,
            "--output-format", "json",
            "--dangerously-skip-permissions",
            "--disable-slash-commands"
        ]

        if let model = model, !model.trimmingCharacters(in: .whitespaces).isEmpty {
            arguments.append(contentsOf: ["--model", model])
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()

                if executablePath.contains("/") {
                    process.executableURL = URL(fileURLWithPath: executablePath)
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    arguments = [executablePath] + arguments
                }

                process.arguments = arguments
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                var env = ProcessInfo.processInfo.environment
                let home = env["HOME"] ?? ("~" as NSString).expandingTildeInPath
                let searchPaths = [
                    "\(home)/.local/bin",
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                    "/usr/bin",
                    "/bin",
                    "/usr/sbin",
                    "/sbin"
                ]
                let currentPath = env["PATH"] ?? ""
                env["PATH"] = (searchPaths + [currentPath]).joined(separator: ":")
                process.environment = env

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: NSError(
                        domain: "TranslationService",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: "启动 AGy CLI 失败: \(error.localizedDescription)"]
                    ))
                    return
                }

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()

                let stdoutString = String(data: stdoutData, encoding: .utf8) ?? ""
                let stderrString = String(data: stderrData, encoding: .utf8) ?? ""

                if process.terminationStatus != 0 {
                    let errMessage = stderrString.isEmpty ? stdoutString : stderrString
                    continuation.resume(throwing: NSError(
                        domain: "TranslationService",
                        code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "AGy CLI 执行异常 (退出码 \(process.terminationStatus)): \(errMessage)"]
                    ))
                    return
                }

                struct AGyJSONOutput: Decodable {
                    let conversation_id: String?
                    let status: String?
                    let response: String?
                    let error: String?
                }

                if let jsonData = stdoutString.data(using: .utf8),
                   let agyResult = try? JSONDecoder().decode(AGyJSONOutput.self, from: jsonData) {
                    if let err = agyResult.error, !err.isEmpty {
                        continuation.resume(throwing: NSError(
                            domain: "TranslationService",
                            code: -4,
                            userInfo: [NSLocalizedDescriptionKey: "AGy 报告错误: \(err)"]
                        ))
                        return
                    }
                    if let response = agyResult.response, !response.isEmpty {
                        continuation.resume(returning: response)
                        return
                    }
                }

                if !stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continuation.resume(returning: stdoutString)
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "TranslationService",
                        code: -5,
                        userInfo: [NSLocalizedDescriptionKey: "AGy CLI 输出了空内容。stderr: \(stderrString)"]
                    ))
                }
            }
        }
    }
}
