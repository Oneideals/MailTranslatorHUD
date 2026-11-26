import XCTest
import MailTranslatorHUD

/// 钉死 `TypewriterPlan` 的打字机节奏封顶：
///
/// 回放循环原本是「逐字回调、10ms/字」，一段 3000 字的长段落要打 30 秒，
/// 用户读完这段的时间远短于此，等待就变成了纯粹的拖沓（整封邮件甚至要几分钟）。
/// 这里把「单段最多 150 个 chunk」定成不变量：段落越长，单次回调的字符数越大，
/// 单段回放时长被封在 1.5 秒以内。
final class TypewriterPlanTests: XCTestCase {

    /// 短文本（≤150 字）保持逐字涌现的观感：chunkSize 必须是 1。
    func testShortTextEmitsOneCharAtATime() {
        let plan = TypewriterPlan.make(characterCount: 10)

        XCTAssertEqual(plan.chunkSize, 1)
    }

    /// 150 字正好是「逐字」的临界点；151 字多出 1 个 chunk，chunkSize 立刻升到 2。
    func testBoundaryAt150() {
        XCTAssertEqual(TypewriterPlan.make(characterCount: 150).chunkSize, 1)
        XCTAssertEqual(TypewriterPlan.make(characterCount: 151).chunkSize, 2)
    }

    /// 长段落封顶：3000 字 / 150 chunk = 每块 20 字，150 × 10ms = 1.5 秒。
    func testLongTextCapsAtOnePointFiveSeconds() {
        let plan = TypewriterPlan.make(characterCount: 3000)

        XCTAssertEqual(plan.chunkSize, 20)
        XCTAssertLessThanOrEqual(plan.estimatedDurationNanos, 1_500_000_000)
    }

    /// 空段落不占用任何回放时间，也不能让 chunkSize 掉到 0（0 会让切块死循环）。
    func testEmptyText() {
        let plan = TypewriterPlan.make(characterCount: 0)

        XCTAssertEqual(plan.chunkSize, 1)
        XCTAssertEqual(plan.estimatedDurationNanos, 0)
    }

    // MARK: - 切块：契约之外的补充覆盖

    /// 切块必须无损：拼回去要和原文逐字符相同，且除最后一块外每块恰好 `chunkSize` 个字。
    func testChunksSplitEvenlyAndPreserveText() {
        let plan = TypewriterPlan.make(characterCount: 3000)
        let source = String(repeating: "译", count: 3000)

        let chunks = plan.chunks(of: source)

        XCTAssertEqual(chunks.count, 150)
        XCTAssertEqual(chunks.dropLast().allSatisfy { $0.count == plan.chunkSize }, true)
        XCTAssertEqual(chunks.joined(), source)
    }

    /// 尾部不足一块时不能丢字：151 字 / chunkSize 2 = 75 块（2 字）+ 1 块（1 字）。
    /// 文本里混入 emoji，确保按 `Character` 切块而不是按 UTF-8 字节，不会切坏字形簇。
    func testChunksDoNotDropTail() {
        let plan = TypewriterPlan.make(characterCount: 151)
        let source = String(repeating: "🌟", count: 151)

        let chunks = plan.chunks(of: source)

        XCTAssertEqual(chunks.count, 76)
        XCTAssertEqual(chunks.last?.count, 1)
        XCTAssertEqual(chunks.joined(), source)
    }
}
