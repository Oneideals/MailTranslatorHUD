import Foundation

/// 会话换代闸的纯逻辑部分（不依赖 `Translation` 框架，因此可以在没有语言包的机器上钉死）
///
/// 为什么需要「作废」而不只是「换代」：会话依附的宿主视图一旦被替换（换目标语言、重建 rootView），
/// 旧会话立刻失效，再使用就是 Apple 的 `fatalError`。而视图被换掉到新会话交出来之间有一段时间窗口：
/// 这期间若 `current()` 仍把旧会话交出去，`generation` 的自增根本来不及拦住它 ——
/// 自增只发生在**新会话到来**时，恰好是旧会话已经失效之后。
/// `invalidate()` 让这个窗口里的 `current()` 直接返回 nil，把崩溃换成一次可解释的降级。
///
/// 另一个必须显式作废的理由：校验只做在「取会话」那一刻是没有用的。跨过 await 之后
/// （翻译一批段落要几百毫秒），会话可能已经被顶掉，所以调用方要拿着 `store()` 发出的代号，
/// 在**每次真正使用会话之前**回来问 `isValid(_:)`。
public struct AppleSessionGenerationGate: Sendable, Equatable {
    /// 当前代号：每次 `store` / `invalidate` 都自增
    public private(set) var generation: Int = 0
    /// 已经存下会话的那一代；作废后回到 nil
    private var storedGeneration: Int?

    public init() {}

    /// 存入一个新会话，返回它所属的代号
    @discardableResult
    public mutating func store() -> Int {
        generation += 1
        storedGeneration = generation
        return generation
    }

    /// 作废当前会话（宿主视图重建 / 目标语言变化时显式调用）
    public mutating func invalidate() {
        generation += 1
        storedGeneration = nil
    }

    /// 某个代号对应的会话是否仍然有效：既得是最新的一代，也确实存过会话
    public func isValid(_ generation: Int) -> Bool {
        storedGeneration == generation && self.generation == generation
    }

    /// 手上是否有可用会话
    public var hasSession: Bool {
        storedGeneration != nil && storedGeneration == generation
    }
}

#if canImport(Translation)
import Translation

/// 从 store 借出的一代会话：会话本体 + 借出时的代号
///
/// 调用方必须把整个租约带着走，而不是只留 `session`：代号是「这批段落还在用同一次会话」的唯一凭据。
///
/// `@unchecked Sendable`：`TranslationSession` 在框架里没有标 `Sendable`（`class TranslationSession`），
/// 但 Apple 自己的 `.translationTask` 就是把它跨上下文交出来的，本 store（actor）也只是持有并转交
/// 同一个引用；所有 `translations(from:)` 调用都在调用方的同一个任务里串行 await。
@available(macOS 15.0, *)
public struct AppleSessionLease: @unchecked Sendable {
    public let session: TranslationSession
    public let generation: Int

    public init(session: TranslationSession, generation: Int) {
        self.session = session
        self.generation = generation
    }
}

/// 系统翻译会话的存放处，也是「旧会话一律判失效」的那道闸
///
/// 存在的理由是两条硬约束：
/// 1. `TranslationSession` 只能由 SwiftUI 的 `.translationTask` 交给视图层，翻译管线
///    （`TranslationService`）自己造不出来；
/// 2. 会话依附的视图一旦消失、或 source/target 变化，旧会话就作废，**继续使用会 `fatalError`**。
///
/// 因此每次 `.translationTask` 触发都 `store(_:)` 一次，并让代号自增；宿主视图被重建时
/// `invalidate()` 立刻作废旧会话；调用方每次真正使用会话之前都回来问一次 `isValid(_:)`。
@available(macOS 15.0, *)
public actor AppleTranslationSessionStore {
    public static let shared = AppleTranslationSessionStore()

    private var gate = AppleSessionGenerationGate()
    private var storedSession: TranslationSession?

    public init() {}

    /// 当前代号（每 store / invalidate 一次就变，供调用链排障时对齐）
    public var generation: Int { gate.generation }

    /// 存入 `.translationTask` 刚交出的会话，并让更早的会话作废
    public func store(_ session: TranslationSession) {
        gate.store()
        storedSession = session
    }

    /// 显式作废：宿主视图被换掉的那一刻调用，旧会话从此不再被交出
    public func invalidate() {
        gate.invalidate()
        storedSession = nil
    }

    /// 取当前代号的会话；还没有会话、或手上的会话已被顶掉 / 作废时返回 nil
    public func current() -> TranslationSession? {
        guard gate.hasSession else { return nil }
        return storedSession
    }

    /// 取当前代号的会话租约（带代号，供后续重新校验）
    public func currentLease() -> AppleSessionLease? {
        guard gate.hasSession, let session = storedSession else { return nil }
        return AppleSessionLease(session: session, generation: gate.generation)
    }

    /// 租约是否仍然可用：每次真正调用 `session.translations(...)` 之前都要问一次
    public func isValid(_ lease: AppleSessionLease) -> Bool {
        gate.isValid(lease.generation) && storedSession != nil
    }
}
#endif
