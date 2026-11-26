#if canImport(Translation)
import SwiftUI
import Translation

/// `TranslationSession` 的宿主视图：把 `.translationTask` 交出的会话存进 store
///
/// 它必须装在一扇**整个 App 生命周期都不关**的窗口里（见 `AppDelegate`）：1×1、全透明、
/// 不接收鼠标事件。绝不能挂在 HUD 上 —— 邮件 App 一关 HUD 就隐藏，隐藏后的会话已经失效，
/// 再拿来翻译就是 `fatalError`。
///
/// 目标语言是视图的输入：语言一变，SwiftUI 会重新触发 `translationTask` 并交出与新语言对应的
/// 新会话，`AppleTranslationSessionStore` 靠自增 generation 顶掉旧会话。
@available(macOS 15.0, *)
public struct TranslationSessionHostView: View {
    private let target: TargetLanguage
    private let store: AppleTranslationSessionStore

    /// 生产用法：会话写回全局 store
    public init(target: TargetLanguage) {
        self.init(target: target, store: .shared)
    }

    /// 测试用法：把会话写进指定 store，避免污染全局单例
    public init(target: TargetLanguage, store: AppleTranslationSessionStore) {
        self.target = target
        self.store = store
    }

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .translationTask(source: nil, target: AppleTranslationService.locale(for: target)) { session in
                await store.store(session)
            }
    }
}
#endif
