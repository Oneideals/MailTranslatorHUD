#if canImport(Translation)
import Foundation
import Translation
import XCTest
import MailTranslatorHUD

/// 钉死 `AppleTranslationService` 里**不需要真实会话**就能验证的那一半：
/// 语言映射、批响应按 `clientIdentifier` 归位、可用性三态的判定。
///
/// 现有代码里这些点一旦出错都是静默故障：
/// - 目标语言映射错（例如把 `zh-Hans` 写成 `zh`）→ 用户选了简体中文却拿到繁体或英文；
/// - 批响应不按标识归位 → 双语对照整篇串段，而界面上显示「翻译完成」；
/// - `needsDownload` 必须当成「不可用」→ 隐藏宿主弹不出下载同意 UI，走系统翻译会永久挂住。
///
/// 这里不访问真实网络、不需要 `TranslationSession` 实例：
/// `TranslationSession.Response` 有公开构造器，可以直接造出乱序 / 缺标识的响应来跑归位逻辑。
@available(macOS 15.0, *)
final class AppleTranslationServiceTests: XCTestCase {

    // MARK: - 夹具

    /// 造一条系统翻译响应。
    /// `identifier` 刻意做成可选：Apple 允许响应不带 `clientIdentifier`，这正是漏归位的入口。
    private static func response(
        _ targetText: String,
        identifier: String?,
        target: TargetLanguage = .zhHans
    ) -> TranslationSession.Response {
        TranslationSession.Response(
            sourceLanguage: Locale.Language(identifier: "en"),
            targetLanguage: AppleTranslationService.locale(for: target),
            sourceText: "<source>",
            targetText: targetText,
            clientIdentifier: identifier
        )
    }

    // MARK: - 1. 语言映射：7 种目标语言都要落到具体的 Locale.Language

    func testLocaleMapping() {
        XCTAssertEqual(
            AppleTranslationService.locale(for: .zhHans),
            Locale.Language(identifier: "zh-Hans"),
            "简体中文必须映射为 zh-Hans（带脚本子标签），"
                + "实际为 \(AppleTranslationService.locale(for: .zhHans).maximalIdentifier)"
        )

        // 逐个国家/地区语言都要求「有对应 identifier」，不能出现空映射
        for target in TargetLanguage.allCases {
            let mapped = AppleTranslationService.locale(for: target)
            XCTAssertEqual(
                mapped,
                Locale.Language(identifier: target.rawValue),
                "\(target) 必须映射为 \(target.rawValue)，实际为 \(mapped.maximalIdentifier)"
            )
            XCTAssertFalse(
                mapped.maximalIdentifier.isEmpty,
                "\(target) 映射出了空 identifier，系统翻译会直接拒绝该语言对"
            )
            XCTAssertNotNil(
                mapped.languageCode,
                "\(target) 映射出的 Locale.Language 缺少 languageCode，系统无法据此匹配语言包"
            )
        }

        // 脚本子标签单独钉一遍：`Locale.Language` 的相等比较对脚本敏感（zh-Hans ≠ zh、zh-Hans ≠ zh-Hant），
        // 但只写 `zh` 时系统可能匹配到繁体语言包——那是「用户选了简体却读到繁体」的经典来源。
        XCTAssertEqual(
            AppleTranslationService.locale(for: .zhHans).script?.identifier,
            "Hans",
            "简体中文必须带 Hans 脚本子标签，实际为 \(String(describing: AppleTranslationService.locale(for: .zhHans).script))"
        )
    }

    // MARK: - 2. 对齐：乱序响应必须按标识还原成入参顺序

    func testAlignOutOfOrder() throws {
        let aligned = try AppleTranslationService.align(
            [
                IdentifiedText(identifier: "2", text: "三"),
                IdentifiedText(identifier: "0", text: "一"),
                IdentifiedText(identifier: "1", text: "二"),
            ],
            expectedCount: 3
        )

        XCTAssertEqual(
            aligned,
            ["一", "二", "三"],
            "必须按 identifier 0/1/2 还原顺序（响应顺序不作数），实际为 \(aligned)"
        )

        XCTAssertEqual(
            try AppleTranslationService.align([], expectedCount: 0),
            [],
            "0 段对应 0 条译文，不得抛错"
        )
    }

    // MARK: - 3. 对齐：漏段必须抛错

    func testAlignMissingThrows() {
        let missingMiddle = [
            IdentifiedText(identifier: "0", text: "一"),
            IdentifiedText(identifier: "2", text: "三"),
        ]

        XCTAssertThrowsError(
            try AppleTranslationService.align(missingMiddle, expectedCount: 3),
            "缺 identifier 1 必须抛错，否则第 1 段会静默拿到空串或别人的译文"
        ) { error in
            XCTAssertEqual(
                error as? AppleTranslationError,
                .missingIndex(1),
                "缺段错误必须指出缺的是第 1 段，实际为 \(error)"
            )
        }

        XCTAssertThrowsError(
            try AppleTranslationService.align([], expectedCount: 2),
            "空批次但期望 2 段必须抛错，而不是返回空数组让整篇译文塌掉"
        )
    }

    // MARK: - 4. 对齐：多段 / 越界必须抛错

    func testAlignExtraThrows() {
        let beyondCount = [
            IdentifiedText(identifier: "0", text: "一"),
            IdentifiedText(identifier: "1", text: "二"),
            IdentifiedText(identifier: "2", text: "多出来的一段"),
        ]

        XCTAssertThrowsError(
            try AppleTranslationService.align(beyondCount, expectedCount: 2),
            "多出 identifier 2 必须抛错，否则多余段落会被塞进数组尾部"
        ) { error in
            XCTAssertEqual(
                error as? AppleTranslationError,
                .indexOutOfRange(index: 2, expectedCount: 2),
                "越界错误必须带出真实段号与期望段数，实际为 \(error)"
            )
        }
    }

    // MARK: - 5. 对齐：重复标识 / 非数字标识（identifier 由系统回填，不能假设它干净）

    func testAlignRejectsDuplicateAndNonNumericIdentifiers() {
        let duplicated = [
            IdentifiedText(identifier: "0", text: "一"),
            IdentifiedText(identifier: "0", text: "又来一遍"),
        ]
        XCTAssertThrowsError(
            try AppleTranslationService.align(duplicated, expectedCount: 2),
            "重复 identifier 必须抛错，否则会有一段静默丢失"
        ) { error in
            XCTAssertEqual(
                error as? AppleTranslationError,
                .duplicateIdentifier("0"),
                "重复标识错误必须带出该标识，实际为 \(error)"
            )
        }

        let nonNumeric = [IdentifiedText(identifier: "paragraph-a", text: "一")]
        XCTAssertThrowsError(
            try AppleTranslationService.align(nonNumeric, expectedCount: 1),
            "非数字 identifier 必须抛错，而不是被当成第 0 段"
        ) { error in
            XCTAssertEqual(
                error as? AppleTranslationError,
                .invalidIdentifier("paragraph-a"),
                "非法标识错误必须带出该标识，实际为 \(error)"
            )
        }

        XCTAssertThrowsError(
            try AppleTranslationService.align([], expectedCount: -1),
            "期望段数为负属于调用方 bug，必须抛错而不是构造负长度数组"
        )
    }

    // MARK: - 6. 可用性判定：needsDownload 必须判不可用（隐藏宿主无法弹下载同意 UI）

    func testIsSupportedStatus() {
        XCTAssertTrue(
            AppleTranslationService.isSupportedStatus(.ready),
            "语言包已安装必须算支持"
        )
        XCTAssertFalse(
            AppleTranslationService.isSupportedStatus(.needsDownload),
            "语言包未安装时必须判不可用：LSUIElement 的隐藏宿主弹不出下载同意 UI，"
                + "走系统翻译会永久卡住而不是回退"
        )
        XCTAssertFalse(
            AppleTranslationService.isSupportedStatus(.unsupported),
            "系统不支持该语言对时必须判不支持，否则会一直卡在失败的系统翻译路径上"
        )
    }

    // MARK: - 7. 可用性映射：框架三态 → 本模块三态

    func testAvailabilityFromStatus() {
        XCTAssertEqual(
            AppleTranslationAvailability.from(.installed),
            .ready,
            "installed 必须映射为 ready"
        )
        XCTAssertEqual(
            AppleTranslationAvailability.from(.supported),
            .needsDownload,
            "supported（未安装）必须映射为 needsDownload，而不是 unsupported"
        )
        XCTAssertEqual(
            AppleTranslationAvailability.from(.unsupported),
            .unsupported,
            "unsupported 必须映射为 unsupported"
        )
    }

    // MARK: - 8. 请求构造：clientIdentifier 必须就是段号字符串

    func testRequestsCarryIndexIdentifiers() {
        let texts = ["第一段", "第二段", "第三段"]
        let requests = AppleTranslationService.requests(for: texts)

        XCTAssertEqual(
            requests.map(\.sourceText),
            texts,
            "请求的 sourceText 必须与入参逐段一致，实际为 \(requests.map(\.sourceText))"
        )
        XCTAssertEqual(
            requests.map { $0.clientIdentifier ?? "<nil>" },
            ["0", "1", "2"],
            "clientIdentifier 必须是 \"\\(index)\"，否则 align 无法把响应归位，"
                + "实际为 \(requests.map { $0.clientIdentifier ?? "<nil>" })"
        )
        XCTAssertEqual(
            AppleTranslationService.requests(for: []).count,
            0,
            "空输入不得构造出空请求占位"
        )
    }

    // MARK: - 9. 响应 → 译文：乱序响应整条路径归位

    func testTranslatedTextsFromResponses() throws {
        let responses = [
            Self.response("第三段", identifier: "2"),
            Self.response("第一段", identifier: "0"),
            Self.response("第二段", identifier: "1"),
        ]

        let texts = try AppleTranslationService.translatedTexts(from: responses, expectedCount: 3)
        XCTAssertEqual(
            texts,
            ["第一段", "第二段", "第三段"],
            "响应乱序时也必须按 clientIdentifier 还原成入参顺序，实际为 \(texts)"
        )
    }

    // MARK: - 10. 响应 → 译文：缺标识 / 数量不符必须抛错

    func testTranslatedTextsRejectsMissingIdentifierAndCountMismatch() {
        let withoutIdentifier = [
            Self.response("第一段", identifier: "0"),
            Self.response("第三段", identifier: nil),
        ]
        XCTAssertThrowsError(
            try AppleTranslationService.translatedTexts(from: withoutIdentifier, expectedCount: 2),
            "响应缺 clientIdentifier 必须抛错，否则这段译文无处归位、会被静默丢掉"
        ) { error in
            XCTAssertEqual(
                error as? AppleTranslationError,
                .missingClientIdentifier,
                "缺标识错误必须是 missingClientIdentifier，实际为 \(error)"
            )
        }

        let shortBatch = [Self.response("第一段", identifier: "0")]
        XCTAssertThrowsError(
            try AppleTranslationService.translatedTexts(from: shortBatch, expectedCount: 3),
            "响应对数少于入参段数必须抛错，而不是返回半篇译文"
        ) { error in
            XCTAssertEqual(
                error as? AppleTranslationError,
                .missingIndex(1),
                "少返回时错误必须指出第一处缺失段号，实际为 \(error)"
            )
        }
    }
}
#endif
