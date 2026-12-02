#if canImport(Translation)
import Foundation
import Translation

/// 系统翻译可用性：把框架的三态 `LanguageAvailability.Status` 收敛成调用方只需要判断的三态
///
/// 为什么要再包一层：`LanguageAvailability.Status` 只能由 `LanguageAvailability.status(from:to:)`
/// 异步取回，调用方（Task 6 的引擎分派）不该被迫 `import Translation` 才知道怎么分支；
/// 而且框架将来新增状态时，这里能一次性把「未知 = 不可用」的兜底语义钉在一处。
@available(macOS 15.0, *)
public enum AppleTranslationAvailability: Equatable, Sendable {
    /// 语言包已安装，可以直接翻译
    case ready
    /// 系统支持该语言对，但语言包还没装（`.supported`）
    ///
    /// 注意：本 App 是 `LSUIElement` / 隐藏宿主窗口，`.translationTask` 的下载同意 UI 弹不出来，
    /// 因此「仅支持但未安装」绝不能走系统翻译（否则 `translations(from:)` 会永久等待一个无法批准
    /// 的下载）。这里只如实描述状态，是否真的可用由 `isSupportedStatus` 统一裁决。
    case needsDownload
    /// 系统不支持该语言对，只能回退 LLM
    case unsupported

    /// 框架状态 → 本模块三态
    ///
    /// 三态的语义是「语言包装没装」，不是「框架支不支持」：`.supported` 映射到 `needsDownload`
    /// 是为了保留可诊断性（据此区分「装包就能用」与「装了也用不了」），但**能不能用**必须再由
    /// `isSupportedStatus` 收敛为「只有 `.installed` 才算」——不能把「能弹下载」当成「能用」。
    public static func from(_ status: LanguageAvailability.Status) -> AppleTranslationAvailability {
        switch status {
        case .installed:
            return .ready
        case .supported:
            return .needsDownload
        case .unsupported:
            return .unsupported
        @unknown default:
            // 框架新增的状态一律当不可用：宁可回退 LLM 出一份译文，也不要卡在未知状态上白屏
            return .unsupported
        }
    }
}

/// 一条带标识的文本：`identifier` 用来把批响应归位到原段落
///
/// 系统翻译的批响应**按请求顺序**返回，但一旦某条响应缺失或框架调整了顺序，
/// 光靠下标归位就会让整篇双语对照串段。这里强制每个元素自带标识，
/// 归位逻辑（`AppleTranslationService.align`）只认标识、不认下标。
@available(macOS 15.0, *)
public struct IdentifiedText: Sendable, Equatable {
    /// 段号字符串（`AppleTranslationService.requests(for:)` 里就是 `"\(index)"`）
    public let identifier: String
    /// 该段的文本
    public let text: String

    public init(identifier: String, text: String) {
        self.identifier = identifier
        self.text = text
    }
}

/// 系统翻译路径抛出的可诊断错误
///
/// 每一种都对应「系统回了结构不可用的响应」的一种具体形态：调用方（Task 6）
/// 据此把整封信回退到 LLM，而不是拿着一篇悄悄错位的译文当成功。
@available(macOS 15.0, *)
public enum AppleTranslationError: Error, Equatable {
    /// 期望段数为负，属于调用方 bug
    case invalidExpectedCount(Int)
    /// 响应里没有 `clientIdentifier`：这段译文无处归位
    case missingClientIdentifier
    /// 标识不是整数段号，无法归位
    case invalidIdentifier(String)
    /// 同一段号出现两次：必然有一段被覆盖
    case duplicateIdentifier(String)
    /// 段号越界：响应条数多于入参段数
    case indexOutOfRange(index: Int, expectedCount: Int)
    /// 漏段：响应条数少于入参段数
    case missingIndex(Int)
}

/// Apple 系统翻译（离线）的可测部分
///
/// 这里只做三件事：把目标语言映射成系统语言、把一批原文打包成带标识的请求、
/// 把一批响应按标识还原成与入参一一对应的译文数组。
/// **会话的获取与生命周期不在这里**：`TranslationSession` 只能由 SwiftUI 的
/// `.translationTask` 提供，且 attached view 消失后继续使用会 `fatalError`，
/// 所以本类型只接收现成的 session 作为参数，绝不缓存、也不自行构造。
///
/// 刻意**不**使用 `TranslationSession(installedSource:target:)`：那个初始化器要求语言包
/// 已安装，等于把「缺包时让系统弹下载」的能力关掉；`translations(from:)` 才是允许
/// 边下边翻的那条路径。
@available(macOS 15.0, *)
public struct AppleTranslationService: Sendable {

    public init() {}

    // MARK: - 语言映射

    /// 目标语言 → 系统翻译认识的语言
    ///
    /// 逐个显式映射而不是直接吃 `TargetLanguage.rawValue`：简体中文必须带脚本子标签
    /// （`zh-Hans`），少了它系统可能匹配到繁体语言包；写成显式 switch 也让
    /// `TargetLanguage` 将来新增成员时这里编译不过，而不是静默产出一个错的语言对。
    public static func locale(for target: TargetLanguage) -> Locale.Language {
        switch target {
        case .zhHans:
            return Locale.Language(identifier: "zh-Hans")
        case .en:
            return Locale.Language(identifier: "en")
        case .ja:
            return Locale.Language(identifier: "ja")
        case .ko:
            return Locale.Language(identifier: "ko")
        case .fr:
            return Locale.Language(identifier: "fr")
        case .de:
            return Locale.Language(identifier: "de")
        case .es:
            return Locale.Language(identifier: "es")
        }
    }

    // MARK: - 可用性

    /// 该可用性是否值得走系统翻译
    ///
    /// 本 App 是 `LSUIElement` + 隐藏宿主窗口，`.translationTask` 的语言包下载同意 UI 弹不出来。
    /// 所以「系统支持但没装包」(`.needsDownload`) 必须判不可用并立即回退，否则
    /// `translations(from:)` 会永久等待一个用户无法批准的下载，HUD 永远停在骨架屏。
    public static func isSupportedStatus(_ availability: AppleTranslationAvailability) -> Bool {
        switch availability {
        case .ready:
            return true
        case .needsDownload, .unsupported:
            return false
        }
    }

    // MARK: - 请求构造

    /// 把一批原文打包成系统翻译的批请求，`clientIdentifier` 就是段号字符串
    ///
    /// 段号写进 `clientIdentifier` 是本任务的关键约定：响应侧的 `clientIdentifier`
    /// 会原样带回，归位逻辑因此不依赖「响应顺序与请求一致」这条文档承诺——
    /// 那条承诺一旦不成立，靠下标归位就会静默串段。
    public static func requests(for texts: [String]) -> [TranslationSession.Request] {
        texts.enumerated().map { index, text in
            TranslationSession.Request(sourceText: text, clientIdentifier: "\(index)")
        }
    }

    // MARK: - 对齐

    /// 把带标识的文本还原成 `0..<expectedCount` 顺序的数组
    ///
    /// 越界、重复、漏段、非数字标识全部抛错：任何一种被放过，双语对照都会错位或空白，
    /// 而界面上显示的是「翻译完成」——静默错误比失败更难排查。
    public static func align(_ items: [IdentifiedText], expectedCount: Int) throws -> [String] {
        guard expectedCount >= 0 else {
            throw AppleTranslationError.invalidExpectedCount(expectedCount)
        }

        var slots = [String?](repeating: nil, count: expectedCount)

        for item in items {
            guard let index = Int(item.identifier) else {
                throw AppleTranslationError.invalidIdentifier(item.identifier)
            }
            guard index >= 0, index < expectedCount else {
                throw AppleTranslationError.indexOutOfRange(index: index, expectedCount: expectedCount)
            }
            guard slots[index] == nil else {
                throw AppleTranslationError.duplicateIdentifier(item.identifier)
            }
            slots[index] = item.text
        }

        var texts: [String] = []
        texts.reserveCapacity(expectedCount)
        for index in 0..<expectedCount {
            guard let text = slots[index] else {
                throw AppleTranslationError.missingIndex(index)
            }
            texts.append(text)
        }
        return texts
    }

    // MARK: - 响应映射

    /// 把一批系统翻译响应映射回与入参一一对应的译文数组
    ///
    /// 单独拆成静态方法（而不是塞进 `translate` 里）：`TranslationSession.Response` 有公开构造器，
    /// 拆出来后「乱序归位 / 缺标识 / 数量不符」三条路径都能在没有真实 session 的情况下被测试钉死。
    /// 真正无法离线覆盖的只剩 `try await session.translations(from:)` 这一句。
    public static func translatedTexts(
        from responses: [TranslationSession.Response],
        expectedCount: Int
    ) throws -> [String] {
        var items: [IdentifiedText] = []
        items.reserveCapacity(responses.count)

        for response in responses {
            guard let identifier = response.clientIdentifier else {
                throw AppleTranslationError.missingClientIdentifier
            }
            items.append(IdentifiedText(identifier: identifier, text: response.targetText))
        }

        return try align(items, expectedCount: expectedCount)
    }

    // MARK: - 整批翻译

    /// 用现成的会话翻译一批原文，返回与入参一一对应的译文
    ///
    /// 空输入直接返回空数组：既省掉一次无意义的系统调用，也避免「0 段请求」在某些实现里
    /// 被当成异常。响应条数不符、标识缺失、标识重复都抛 `AppleTranslationError`，
    /// 是否降级回 LLM 由调用方决定。
    ///
    /// `target` 不参与实现体：会话的目标语言已经由获取会话的 `.translationTask(source:target:)`
    /// 决定，这里再按参数指定一次语言是不可能的（`translationTask` 的 target 变了就会给新会话）。
    /// 保留该参数是为了让调用点的契约显式可见——Task 6 用它挑会话、记指纹，
    /// 也避免出现「以为在译 A、实际在译 B」这种只能靠运行时发现的隐式行为。
    public func translate(
        _ texts: [String],
        target: TargetLanguage,
        session: TranslationSession
    ) async throws -> [String] {
        guard !texts.isEmpty else { return [] }

        let responses = try await session.translations(from: Self.requests(for: texts))
        return try Self.translatedTexts(from: responses, expectedCount: texts.count)
    }
}
#endif
