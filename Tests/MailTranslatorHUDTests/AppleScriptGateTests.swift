import XCTest
import MailTranslatorHUD

/// 钉死 AppleScript 闸的重入行为：主线程自锁会让整个 App 停摆，
/// 表现为 HUD 再也弹不出来、定时器与 dispatch 全部失效。
final class AppleScriptGateTests: XCTestCase {

    func testReentrantCallReturnsNilInsteadOfDeadlocking() {
        let gate = AppleScriptGate()

        let result = gate.run { gate.run { 99 } ?? 1 }

        XCTAssertEqual(result, 1, "外层正常返回；重入必须立刻返回 nil 而不是等锁")
    }

    func testReentrantBodyIsNeverExecuted() {
        let gate = AppleScriptGate()
        var nestedRan = false

        gate.run { () -> Int? in
            _ = gate.run { () -> Int? in
                nestedRan = true
                return 2
            }
            return 1
        }

        XCTAssertFalse(nestedRan, "重入时不能再跑一次 NSAppleScript，否则会 EXC_BAD_ACCESS")
    }

    func testLockReleasedAfterBodySoNextCallRuns() {
        let gate = AppleScriptGate()

        XCTAssertEqual(gate.run { 1 }, 1)
        XCTAssertEqual(gate.run { 2 }, 2, "上一次执行结束必须释放闸，后续调用不能被永久挡住")
    }
}
