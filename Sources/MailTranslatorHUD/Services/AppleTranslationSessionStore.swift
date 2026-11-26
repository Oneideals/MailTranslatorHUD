#if canImport(Translation)
import Foundation
import Translation

/// 系统翻译会话的存放处，也是「旧会话一律判失效」的那道闸
///
/// 存在的理由是两条硬约束：
/// 1. `TranslationSession` 只能由 SwiftUI 的 `.translationTask` 交给视图层，翻译管线
///    （`TranslationService`）自己造不出来；
/// 2. 会话依附的视图一旦消失、或 source/target 变化，旧会话就作废，**继续使用会 `fatalError`**。
///
/// 因此每次 `.translationTask` 触发都 `store(_:)` 一次，并让 `generation` 自增；
/// `current()` 只交出与当前 generation 一致的会话。换目标语言、换宿主视图后，
/// 任何还攥着旧会话的调用方都拿不到它，只能走回退路径 —— 崩溃换成一次可解释的降级。
@available(macOS 15.0, *)
public actor AppleTranslationSessionStore {
    public static let shared = AppleTranslationSessionStore()

    /// 换代计数：每 `store` 一次加一，用于判定手上的会话是否已被顶掉
    public private(set) var generation: Int = 0

    private var storedSession: TranslationSession?
    private var storedGeneration: Int = 0

    public init() {}

    /// 存入 `.translationTask` 刚交出的会话，并让更早的会话作废
    public func store(_ session: TranslationSession) {
        generation += 1
        storedSession = session
        storedGeneration = generation
    }

    /// 取当前 generation 的会话；还没有会话、或手上的会话已被顶掉时返回 nil
    public func current() -> TranslationSession? {
        guard storedGeneration == generation else { return nil }
        return storedSession
    }
}
#endif
