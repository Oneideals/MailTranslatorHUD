import XCTest
import MailTranslatorHUD

/// 钉死系统翻译会话的「换代闸」：`AppleSessionGenerationGate`
///
/// 这是 `AppleTranslationSessionStore` 里唯一能在没有语言包、没有真实会话的机器上被钉死的部分，
/// 而它恰好就是防住 Apple `fatalError` 的那一层：
/// "Attempted to use TranslationSession after the view it was attached to has disappeared"。
///
/// 关键不变量（本轮修的就是它）：**显式作废必须让旧代的会话立刻失效**。
/// 只靠 `store()` 自增代号是不够的 —— 自增发生在「新会话到来」时，而旧会话在新会话到来之前
/// 就已经随宿主视图一起失效了，那段窗口里 `current()` 仍会把死会话交出去。
final class AppleSessionGateTests: XCTestCase {

    func testStoreIssuesUsableGeneration() {
        var gate = AppleSessionGenerationGate()

        XCTAssertFalse(gate.hasSession, "刚装好还没有任何会话")
        XCTAssertFalse(gate.isValid(0), "从来没有存过会话时，代号 0 也不得判有效")

        let first = gate.store()
        XCTAssertEqual(first, 1, "第一个会话的代号从 1 起")
        XCTAssertTrue(gate.hasSession)
        XCTAssertTrue(gate.isValid(first), "刚存下的会话必须有效")
    }

    func testStoreSupersedesPreviousGeneration() {
        var gate = AppleSessionGenerationGate()
        let first = gate.store()
        let second = gate.store()

        XCTAssertNotEqual(first, second, "每次 store 都必须换一代")
        XCTAssertFalse(gate.isValid(first), "旧代的租约必须失效：继续用就是 Apple 的 fatalError")
        XCTAssertTrue(gate.isValid(second))
    }

    func testInvalidateDropsLiveSessionImmediately() {
        var gate = AppleSessionGenerationGate()
        let leaseGeneration = gate.store()

        // 宿主视图被重建：作废动作发生时，新会话还没交出来
        gate.invalidate()

        XCTAssertFalse(gate.hasSession, "作废之后不得再交出旧会话")
        XCTAssertFalse(gate.isValid(leaseGeneration), "作废必须让手持旧租约的调用方在下次使用前就被拦下")
        XCTAssertGreaterThan(gate.generation, leaseGeneration, "作废也是一次换代")

        // 新会话到来后要能重新可用
        let next = gate.store()
        XCTAssertTrue(gate.isValid(next))
        XCTAssertFalse(gate.isValid(leaseGeneration), "作废前的租约在新会话下仍然无效")
    }

    func testUnknownGenerationIsInvalid() {
        var gate = AppleSessionGenerationGate()
        let leaseGeneration = gate.store()

        XCTAssertFalse(gate.isValid(leaseGeneration + 1), "凭空出现的代号不得判有效")
        XCTAssertFalse(gate.isValid(-1), "负代号不得判有效")
    }

    func testInvalidateWithoutSessionKeepsGateClosed() {
        // 冷启动路径：先 invalidate（宿主视图要重建）、再等会话
        var gate = AppleSessionGenerationGate()
        gate.invalidate()
        XCTAssertFalse(gate.hasSession)
        XCTAssertFalse(gate.isValid(gate.generation), "没有会话时任何代号都不得判有效")
    }
}
