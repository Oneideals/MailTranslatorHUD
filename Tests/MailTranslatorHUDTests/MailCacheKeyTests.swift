import Foundation
import XCTest
import CryptoKit
import MailTranslatorHUD

/// 钉死缓存键的构成：邮件 ID + 正文 + 目标语言 + 翻译指纹（provider / 模型 / 提示词版本）
/// 只要其中任何一维发生变化，键就必须变化，否则用户换模型后会读到上一次的旧译文。
final class MailCacheKeyTests: XCTestCase {

    // MARK: - 夹具

    private let mailId = "M-0001"
    private let englishContent = "Hello team, please review the attached draft before Friday."
    private let chineseContent = "你好"

    private func makeFingerprint(
        provider: TranslationProvider = .deepseek,
        model: String = "deepseek-chat",
        promptVersion: String = "v1"
    ) -> TranslationFingerprint {
        TranslationFingerprint(provider: provider, model: model, promptVersion: promptVersion)
    }

    private func makeKey(
        mailId: String? = nil,
        content: String? = nil,
        targetLang: TargetLanguage = .zhHans,
        fingerprint: TranslationFingerprint? = nil
    ) -> String {
        MailCacheService.makeCacheKey(
            mailId: mailId ?? self.mailId,
            content: content ?? self.englishContent,
            targetLang: targetLang,
            fingerprint: fingerprint ?? self.makeFingerprint()
        )
    }

    // MARK: - 1. 稳定性与摘要格式

    func testKeyStableAnd64Hex() {
        let first = makeKey()
        let second = makeKey()

        XCTAssertEqual(first, second, "同一组入参必须得到完全相同的缓存键，否则缓存永远命中不了")
        XCTAssertEqual(first.count, 64, "SHA256 的十六进制摘要必须正好 64 个字符，实际为 \(first.count)")
        XCTAssertNotNil(
            first.range(of: "^[0-9a-f]{64}$", options: .regularExpression),
            "缓存键必须只含小写十六进制字符（同时作为磁盘文件名），实际为 \(first)"
        )
    }

    // MARK: - 2. 模型维度

    func testKeyChangesWithModel() {
        let chat = makeKey(fingerprint: makeFingerprint(model: "deepseek-chat"))
        let reasoner = makeKey(fingerprint: makeFingerprint(model: "deepseek-reasoner"))

        XCTAssertNotEqual(chat, reasoner, "deepseek-chat 改成 deepseek-reasoner 后缓存键必须变化，否则会读到旧模型的译文")
    }

    // MARK: - 3. provider 维度

    func testKeyChangesWithProvider() {
        // 计划原文要求「.deepseek 与 .appleSystem 键必须不同」，但 .appleSystem 是 Task 6 才加入
        // TranslationProvider 的 case，Task 1 的文件清单不含 Models/AppSettings.swift，无法引用它。
        // 因此这里两件事都做：
        //   (a) 用现存的 .deepseek / .mock 钉死「provider 参与键」这一行为；
        //   (b) 对 TranslationProvider.allCases 做两两比较 —— Task 6 落地 .appleSystem 后，
        //       计划指定的那一对自动被覆盖，本测试无需再改。
        let deepseekKey = makeKey(fingerprint: makeFingerprint(provider: .deepseek, model: "same-model"))
        let mockKey = makeKey(fingerprint: makeFingerprint(provider: .mock, model: "same-model"))
        XCTAssertNotEqual(deepseekKey, mockKey, ".deepseek 与 .mock 必须得到不同的缓存键")

        var seen: [String: TranslationProvider] = [:]
        for provider in TranslationProvider.allCases {
            let key = makeKey(fingerprint: makeFingerprint(provider: provider, model: "same-model"))
            if let collided = seen[key] {
                XCTFail("provider \(provider) 与 \(collided) 生成了同一个缓存键 \(key)")
            }
            seen[key] = provider
        }
        XCTAssertGreaterThanOrEqual(
            seen.count, 5,
            "TranslationProvider 现有 \(TranslationProvider.allCases.count) 个 case，任何一个没进指纹都会让不同键的数量下降"
        )
    }

    // MARK: - 4. 提示词版本维度

    func testKeyChangesWithPromptVersion() {
        XCTAssertEqual(makeFingerprint().promptVersion, "v1", "promptVersion 的默认值必须是 v1")

        let v1 = makeKey(fingerprint: makeFingerprint(promptVersion: "v1"))
        let v2 = makeKey(fingerprint: makeFingerprint(promptVersion: "v2"))

        XCTAssertNotEqual(v1, v2, "提示词版本从 v1 升到 v2 后缓存键必须变化，否则新提示词会读到旧提示词产出的译文")
    }

    // MARK: - 5. 旧三参键不可复现

    func testOldThreeArgumentKeyNotReproduced() {
        // 旧算法：SHA256("mailId_content_targetLang")，不含 provider / 模型 / 提示词版本
        let legacyRaw = "\(mailId)_\(englishContent)_\(TargetLanguage.zhHans.rawValue)"
        let legacyKey = SHA256.hash(data: Data(legacyRaw.utf8))
            .compactMap { String(format: "%02x", $0) }
            .joined()

        XCTAssertTrue(legacyRaw.hasSuffix("_zh-Hans"), "旧算法拼接串的形态应为 mailId_content_zh-Hans，实际为 \(legacyRaw)")
        XCTAssertEqual(legacyKey.count, 64, "旧键重算若失败（得到空串），下面的不相等断言会假通过，先钉死它确实是 SHA256 摘要")

        let currentKey = makeKey()
        XCTAssertNotEqual(
            currentKey, legacyKey,
            "新键必须与旧的三参键不同，否则升级后会误命中旧模型写入的磁盘缓存"
        )
    }

    // MARK: - 6. 正文维度

    func testChineseContentDifferentFromEnglish() {
        let chineseKey = makeKey(content: chineseContent)
        let englishKey = makeKey(content: englishContent)

        XCTAssertNotEqual(chineseKey, englishKey, "「你好」与 \"hello\" 这类不同正文必须得到不同缓存键")
        XCTAssertNotEqual(makeKey(content: ""), chineseKey, "空正文也不能与有正文的邮件共用缓存键")
    }
}
