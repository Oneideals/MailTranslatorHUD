import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死「改目标语言」与「系统翻译不可用」不是同一件事。
///
/// 用户改目标语言 → `AppDelegate` 会作废会话并换宿主视图 → 正在飞的那次系统翻译随即以
/// `appleSessionUnavailable` 失败。旧实现把它当成「系统翻译不可用」，于是：
/// - 为一次**马上要被丢弃**的翻译再发一轮付费请求（回退到 LLM，可能真的计费）；
/// - 给出一句与实际原因不符的提示（「系统翻译不可用，已回退到 …」）。
///
/// 判据是「请求的目标语言 vs 当前设置」：不一致就不该回退，应当当成取消安静结束
/// （调用方本来就会用新语言重新发起一次）。
final class TargetLanguageDriftTests: XCTestCase {

    // MARK: - 1. 没变：照旧回退

    func testSameTargetLanguageStillFallsBack() {
        XCTAssertFalse(
            TranslationService.targetLanguageDrifted(requested: .zhHans, current: .zhHans),
            "目标语言没变时，系统翻译失败就是「系统不可用」，必须照旧回退（否则用户彻底没有译文）"
        )
        XCTAssertFalse(
            TranslationService.targetLanguageDrifted(requested: .ja, current: .ja),
            "目标语言没变时不得误判成漂移"
        )
    }

    // MARK: - 2. 变了：不得回退

    func testChangedTargetLanguageAbandonsFallback() {
        XCTAssertTrue(
            TranslationService.targetLanguageDrifted(requested: .zhHans, current: .en),
            "请求的是中文、设置已改成英文：这份译文用户马上就会丢弃，回退只是白烧一轮请求"
        )
        XCTAssertTrue(
            TranslationService.targetLanguageDrifted(requested: .en, current: .zhHans),
            "反向同理：判据是对称的"
        )
        XCTAssertTrue(
            TranslationService.targetLanguageDrifted(requested: .zhHans, current: .ja),
            "任何语言之间的切换都必须被识别出来"
        )
    }

    // MARK: - 3. 判据必须真的读到设置里那一格

    /// 读口读错格子的后果是静默的：判据永远拿到默认值，漂移永远发现不了，
    /// 于是修复形同不存在。这里直接写 `@AppStorage` 的底层键，再从非隔离读口取回。
    func testCurrentTargetLanguageReadsAppStorageSlot() {
        let key = AppSettings.targetLanguageDefaultsKey
        let original = UserDefaults.standard.string(forKey: key)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.set(TargetLanguage.ja.rawValue, forKey: key)
        XCTAssertEqual(
            AppSettings.currentTargetLanguage,
            .ja,
            "非隔离读口必须与 `@AppStorage(\"targetLanguage\")` 落在同一格，实际 = \(AppSettings.currentTargetLanguage)"
        )

        // 键不存在时与 `@AppStorage` 的默认值保持一致（`.zhHans`）：
        // 否则「刚装好、还没改过语言」的机器上会凭空判出一次漂移。
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(
            AppSettings.currentTargetLanguage,
            .zhHans,
            "没有这个键时必须回落到 `@AppStorage` 的默认值 .zhHans"
        )
    }
}
