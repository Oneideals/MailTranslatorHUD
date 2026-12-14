import Foundation
import XCTest
import MailTranslatorHUD

/// 钉死 `BatchTranslation.translate` 的渐进式并发批处理契约：
/// 并发窗口夹紧（默认 2 / 显式 1 / 上限 4 / ≤0 归 1）、乱序对齐与原邮件偏移回调、
/// 异步回调等待、空输入/预取消零请求、运行中取消传播及失败 fail-fast 取消兄弟。
final class ProgressiveBatchTranslationTests: XCTestCase {

    // MARK: - 可控同步原语（actor 门禁 + 超时释放，不用 sleep 推断并发）

    private enum HarnessError: Error, Equatable { case timedOut(String), invalidPayload(String) }
    private enum GateKey: Hashable, Sendable { case request(Int), callback(Int) }
    private enum WaiterState { case waiting(@Sendable (State) -> Bool, CheckedContinuation<Void, Error>), preResolved(Error) }
    private struct CallbackRecord: Sendable, Equatable { let startIndex: Int; let texts: [String] }
    private enum Event: Sendable, Equatable { case enter(Int), exit(Int) }

    private struct State: Sendable {
        var startedBatches: [Int] = [], activeCount = 0, maxActive = 0, cancelledBatches: [Int] = []
        var callbacks: [CallbackRecord] = [], callbacksFinished = 0, translateReturned = false, callbacksAtReturn: Int?
        var events: [Event] = [], releasedGates: Set<GateKey> = [], cancelledGates: Set<GateKey> = [], preStartWaiting = false
    }

    private actor ProgressiveHarness {
        private let gatedBatches: Set<Int>, batchFailures: [Int: Int], gateCallbacks: Bool
        private var state = State(), waiters: [UUID: WaiterState] = [:], isShutDown = false
        private(set) var timeoutError: HarnessError?
        private var preStartArmed = false, preStartCont: CheckedContinuation<Void, Never>?

        init(gatedBatches: Set<Int> = [], batchFailures: [Int: Int] = [:], gateCallbacks: Bool = false) {
            self.gatedBatches = gatedBatches; self.batchFailures = batchFailures; self.gateCallbacks = gateCallbacks
        }

        func snapshot() -> State { state }
        func enterRequest(startIndex: Int) -> (gated: Bool, failureStatus: Int?) {
            state.startedBatches.append(startIndex); state.activeCount += 1
            state.maxActive = max(state.maxActive, state.activeCount); state.events.append(.enter(startIndex))
            evaluateWaiters(); return (gatedBatches.contains(startIndex), batchFailures[startIndex])
        }
        func exitRequest(startIndex: Int) { state.activeCount = max(0, state.activeCount - 1); state.events.append(.exit(startIndex)); evaluateWaiters() }
        func releaseGate(_ key: GateKey) { state.releasedGates.insert(key); evaluateWaiters() }
        func cancelGate(_ key: GateKey) {
            guard !state.releasedGates.contains(key) else { return }
            if state.cancelledGates.insert(key).inserted, case .request(let idx) = key { state.cancelledBatches.append(idx) }
            evaluateWaiters()
        }
        func waitGate(_ key: GateKey) async throws {
            if isShutDown { throw timeoutError ?? HarnessError.timedOut("shutdown") }
            if Task.isCancelled { cancelGate(key); throw CancellationError() }
            do { try await waitUntil(timeoutSeconds: 5.0, "gate \(key)") { $0.releasedGates.contains(key) || $0.cancelledGates.contains(key) } }
            catch is CancellationError { cancelGate(key); throw CancellationError() }
            if state.cancelledGates.contains(key) { throw CancellationError() }
        }
        func enterCallback(startIndex: Int, texts: [String]) async throws {
            state.callbacks.append(CallbackRecord(startIndex: startIndex, texts: texts)); evaluateWaiters()
            if gateCallbacks { try await waitGate(.callback(startIndex)) }
        }
        func finishCallback() { state.callbacksFinished += 1; evaluateWaiters() }
        func markReturned() { state.translateReturned = true; state.callbacksAtReturn = state.callbacksFinished; evaluateWaiters() }
        func waitUntilArmed() async {
            state.preStartWaiting = true; evaluateWaiters()
            if !preStartArmed && !isShutDown { await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in preStartCont = c } }
        }
        func armStart() { preStartArmed = true; preStartCont?.resume(); preStartCont = nil }
        func waitUntil(timeoutSeconds: Double = 2.0, _ description: String, where predicate: @escaping @Sendable (State) -> Bool) async throws {
            if isShutDown { throw timeoutError ?? HarnessError.timedOut(description) }
            if predicate(state) { return }
            let id = UUID()
            let timeoutTask = Task.detached { try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000)); await self.failWaiter(id: id, error: HarnessError.timedOut(description)) }
            defer { timeoutTask.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if isShutDown { cont.resume(throwing: timeoutError ?? HarnessError.timedOut(description)); return }
                    if predicate(state) { cont.resume(); return }
                    if case .preResolved(let err) = waiters[id] { waiters[id] = nil; cont.resume(throwing: err); return }
                    if Task.isCancelled { cont.resume(throwing: CancellationError()); return }
                    waiters[id] = .waiting(predicate, cont)
                }
            } onCancel: { Task { await self.failWaiter(id: id, error: CancellationError()) } }
        }
        private func failWaiter(id: UUID, error: Error) {
            switch waiters[id] { case .waiting(_, let cont): waiters[id] = nil; cont.resume(throwing: error); case .preResolved, nil: waiters[id] = .preResolved(error) }
        }
        private func evaluateWaiters() { for (id, entry) in waiters { if case .waiting(let pred, let cont) = entry, pred(state) { waiters[id] = nil; cont.resume() } } }
        func shutdown(timedOutLabel: String? = nil) {
            if let timedOutLabel, timeoutError == nil { timeoutError = .timedOut(timedOutLabel) }
            isShutDown = true; armStart()
            let err = timeoutError ?? HarnessError.timedOut("shutdown")
            for (_, entry) in waiters { if case .waiting(_, let cont) = entry { cont.resume(throwing: err) } }
            waiters.removeAll()
        }
    }

    // MARK: - 离线夹具与共享验证

    private static func makeClient(harness: ProgressiveHarness) -> LLMClient {
        let config = TranslationConfig(provider: .deepseek, apiEndpoint: "https://api.deepseek.com/v1", apiKey: "test-key", modelName: "deepseek-chat")
        return LLMClient(config: config, dataTask: { request in
            let url = request.url ?? URL(string: "https://api.deepseek.com/v1/chat/completions")!
            guard let body = request.httpBody, let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let prompt = (json["messages"] as? [[String: Any]])?.last?["content"] as? String else {
                throw HarnessError.invalidPayload("missing prompt")
            }
            let lines: [(index: Int, text: String)] = (prompt.components(separatedBy: "【待翻译段落】").last ?? prompt).split(separator: "\n").compactMap { line in
                guard let dot = line.firstIndex(of: "."), let idx = Int(line[..<dot]), line[line.index(after: dot)...].hasPrefix(" ") else { return nil }
                return (idx, String(line[line.index(dot, offsetBy: 2)...]))
            }
            guard lines.count <= BatchTranslation.maxParagraphsPerBatch, let first = lines.first, first.text.hasPrefix("P"),
                  let startIndex = Int(first.text.dropFirst()),
                  let okResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
                throw HarnessError.invalidPayload("unexpected batch payload")
            }
            return try await withTaskCancellationHandler {
                let plan = await harness.enterRequest(startIndex: startIndex)
                do {
                    if plan.gated { try await harness.waitGate(.request(startIndex)) }
                    if let status = plan.failureStatus, let errResp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) {
                        await harness.exitRequest(startIndex: startIndex); return (Data(#"{"error":"simulated"}"#.utf8), errResp)
                    }
                    let payload = try JSONSerialization.data(withJSONObject: ["translations": lines.map { ["index": $0.index, "text": "T-\($0.text)"] }])
                    let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["role": "assistant", "content": String(decoding: payload, as: UTF8.self)]]]])
                    await harness.exitRequest(startIndex: startIndex); return (data, okResp)
                } catch { await harness.exitRequest(startIndex: startIndex); throw error }
            } onCancel: { Task { await harness.cancelGate(.request(startIndex)) } }
        })
    }

    private static func yieldScheduler() async { for _ in 0..<5 { await Task.yield() } }

    private func awaitResult(_ task: Task<[String], Error>, harness: ProgressiveHarness, label: String, timeoutSeconds: Double = 2.0) async throws -> [String] {
        let watchdog = Task { try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000)); await harness.shutdown(timedOutLabel: label); task.cancel() }
        defer { watchdog.cancel() }
        do { let value = try await task.value; if let err = await harness.timeoutError { throw err }; return value }
        catch { if let err = await harness.timeoutError { throw err }; throw error }
    }

    private func withHarness(
        gatedBatches: Set<Int> = [], batchFailures: [Int: Int] = [:], gateCallbacks: Bool = false,
        paragraphs: [String], concurrency: Int? = nil, useDefaultArgs: Bool = false, recordReturn: Bool = false, preCancel: Bool = false,
        body: (ProgressiveHarness, Task<[String], Error>) async throws -> Void
    ) async throws {
        let harness = ProgressiveHarness(gatedBatches: gatedBatches, batchFailures: batchFailures, gateCallbacks: gateCallbacks)
        let client = Self.makeClient(harness: harness)
        let callback: @Sendable (Int, [String]) async -> Void = { startIndex, texts in
            await withTaskCancellationHandler {
                do { try await harness.enterCallback(startIndex: startIndex, texts: texts); await harness.finishCallback() } catch {}
            } onCancel: { Task { await harness.cancelGate(.callback(startIndex)) } }
        }
        let task = Task { () -> [String] in
            if preCancel { await harness.waitUntilArmed() }
            let out: [String]
            if let concurrency { out = try await BatchTranslation.translate(paragraphs: paragraphs, targetLang: .zhHans, client: client, maxConcurrentRequests: concurrency, onBatchComplete: callback) }
            else if useDefaultArgs { out = try await BatchTranslation.translate(paragraphs: paragraphs, targetLang: .zhHans, client: client) }
            else { out = try await BatchTranslation.translate(paragraphs: paragraphs, targetLang: .zhHans, client: client, onBatchComplete: callback) }
            if recordReturn { await harness.markReturned() }
            return out
        }
        defer { task.cancel() }
        do { try await body(harness, task); await harness.shutdown() } catch { task.cancel(); await harness.shutdown(); _ = try? await task.value; throw error }
    }

    private func assertWindow(paragraphCount: Int, expectedConcurrency: Int, explicitConcurrency: Int?) async throws {
        let paragraphs = (0..<paragraphCount).map { "P\($0)" }
        let offsets = Array(stride(from: 0, to: paragraphCount, by: BatchTranslation.maxParagraphsPerBatch))
        try await withHarness(gatedBatches: Set(offsets), paragraphs: paragraphs, concurrency: explicitConcurrency, useDefaultArgs: explicitConcurrency == nil) { harness, task in
            try await harness.waitUntil("initial \(expectedConcurrency) concurrent") { $0.startedBatches.count >= expectedConcurrency }
            await Self.yieldScheduler()
            let initial = await harness.snapshot()
            XCTAssertEqual(initial.activeCount, expectedConcurrency); XCTAssertEqual(initial.startedBatches.count, expectedConcurrency)
            // 保持第 2..K 个槽位占满，逐波释放验证补槽与并发上限
            await harness.releaseGate(.request(initial.startedBatches[0]))
            try await harness.waitUntil("wave 2") { $0.startedBatches.count >= expectedConcurrency + 1 }
            let wave2 = await harness.snapshot()
            await harness.releaseGate(.request(wave2.startedBatches[expectedConcurrency]))
            try await harness.waitUntil("wave 3") { $0.startedBatches.count >= expectedConcurrency + 2 }
            for offset in offsets { await harness.releaseGate(.request(offset)) }
            let result = try await awaitResult(task, harness: harness, label: "window \(expectedConcurrency)")
            let final = await harness.snapshot()
            XCTAssertEqual(final.maxActive, expectedConcurrency); XCTAssertEqual(final.startedBatches.count, offsets.count); XCTAssertEqual(result, paragraphs.map { "T-\($0)" })
        }
    }

    private func assertSerial(concurrency: Int) async throws {
        let paragraphs = (0..<14).map { "P\($0)" }, offsets = [0, 6, 12]
        try await withHarness(gatedBatches: Set(offsets), paragraphs: paragraphs, concurrency: concurrency) { harness, task in
            for (step, offset) in offsets.enumerated() {
                try await harness.waitUntil("serial step \(step)") { $0.startedBatches.count >= step + 1 }
                await Self.yieldScheduler()
                let snap = await harness.snapshot()
                XCTAssertEqual(snap.activeCount, 1); XCTAssertEqual(snap.startedBatches.count, step + 1); await harness.releaseGate(.request(offset))
            }
            let result = try await awaitResult(task, harness: harness, label: "serial \(concurrency)")
            let final = await harness.snapshot()
            XCTAssertEqual(final.maxActive, 1); XCTAssertEqual(final.startedBatches, offsets)
            for i in 0..<(offsets.count - 1) {
                XCTAssertLessThan(try XCTUnwrap(final.events.firstIndex(of: .exit(offsets[i]))), try XCTUnwrap(final.events.firstIndex(of: .enter(offsets[i + 1]))))
            }
            XCTAssertEqual(result, paragraphs.map { "T-\($0)" })
        }
    }

    // MARK: - 并发度夹紧与串行/并行调度

    func testDefaultConcurrencyIsTwo() async throws { try await assertWindow(paragraphCount: 20, expectedConcurrency: 2, explicitConcurrency: nil) }
    func testExplicitConcurrencyOneRunsSerially() async throws { try await assertSerial(concurrency: 1) }
    func testConcurrencyClampedToFourMaximum() async throws { try await assertWindow(paragraphCount: 36, expectedConcurrency: 4, explicitConcurrency: 8) }
    func testZeroAndNegativeConcurrencyClampToOne() async throws { try await assertSerial(concurrency: 0); try await assertSerial(concurrency: -3) }

    // MARK: - 渐进回调、乱序对齐与回调等待

    func testFirstBatchCallbackFiresBeforeSlowBatchCompletes() async throws {
        let paragraphs = (0..<12).map { "P\($0)" }
        try await withHarness(gatedBatches: [0, 6], paragraphs: paragraphs, concurrency: 2) { harness, task in
            try await harness.waitUntil("both active") { $0.startedBatches.count == 2 }
            await harness.releaseGate(.request(0))
            try await harness.waitUntil("batch 0 callback") { $0.callbacks.contains { $0.startIndex == 0 } }
            let mid = await harness.snapshot()
            XCTAssertEqual(mid.activeCount, 1, "慢批 6 仍在请求中时，首批 0 回调必须已先完成"); XCTAssertEqual(mid.callbacks.map(\.startIndex), [0])
            await harness.releaseGate(.request(6))
            let result = try await awaitResult(task, harness: harness, label: "first callback")
            XCTAssertEqual(result, paragraphs.map { "T-\($0)" })
        }
    }

    func testOutOfOrderCompletionAlignsResultAndOffsets() async throws {
        let paragraphs = (0..<15).map { "P\($0)" }
        try await withHarness(gatedBatches: [0, 6, 12], paragraphs: paragraphs, concurrency: 2) { harness, task in
            try await harness.waitUntil("batches 0 and 6 active") { $0.startedBatches.count == 2 }
            await harness.releaseGate(.request(6))
            try await harness.waitUntil("offset 6 callback & 12 active") { $0.callbacks.contains { $0.startIndex == 6 } && $0.startedBatches.contains(12) }
            await harness.releaseGate(.request(12))
            try await harness.waitUntil("offset 12 callback") { $0.callbacks.contains { $0.startIndex == 12 } }
            let beforeSlow = await harness.snapshot(); XCTAssertEqual(beforeSlow.callbacks.map(\.startIndex), [6, 12])
            await harness.releaseGate(.request(0))
            let result = try await awaitResult(task, harness: harness, label: "out-of-order")
            let final = await harness.snapshot()
            XCTAssertEqual(result, paragraphs.map { "T-\($0)" })
            XCTAssertEqual(final.callbacks, [
                CallbackRecord(startIndex: 6, texts: (6..<12).map { "T-P\($0)" }),
                CallbackRecord(startIndex: 12, texts: (12..<15).map { "T-P\($0)" }),
                CallbackRecord(startIndex: 0, texts: (0..<6).map { "T-P\($0)" })
            ])
        }
    }
    func testTranslateAwaitsAsyncCallbacksBeforeReturning() async throws {
        let paragraphs = (0..<12).map { "P\($0)" }
        try await withHarness(gateCallbacks: true, paragraphs: paragraphs, concurrency: 2, recordReturn: true) { harness, task in
            try await harness.waitUntil("callback 1 entered") { $0.callbacks.count >= 1 }
            await Self.yieldScheduler(); let mid1 = await harness.snapshot(); XCTAssertFalse(mid1.translateReturned)
            await harness.releaseGate(.callback(mid1.callbacks[0].startIndex))
            try await harness.waitUntil("callback 1 finished") { $0.callbacksFinished >= 1 }
            try await harness.waitUntil("callback 2 entered") { $0.callbacks.count >= 2 }
            await Self.yieldScheduler(); let mid2 = await harness.snapshot(); XCTAssertFalse(mid2.translateReturned)
            await harness.releaseGate(.callback(mid2.callbacks[1].startIndex))
            let result = try await awaitResult(task, harness: harness, label: "await callbacks")
            let final = await harness.snapshot()
            XCTAssertEqual(result, paragraphs.map { "T-\($0)" }); XCTAssertEqual(final.callbacksAtReturn, 2)
        }
    }

    // MARK: - 边界、取消传播与 Fail-Fast 兄弟取消

    func testEmptyParagraphsMakesZeroRequestsAndZeroCallbacks() async throws {
        try await withHarness(paragraphs: []) { harness, task in
            let result = try await awaitResult(task, harness: harness, label: "empty")
            let snap = await harness.snapshot()
            XCTAssertEqual(result, []); XCTAssertTrue(snap.startedBatches.isEmpty); XCTAssertTrue(snap.callbacks.isEmpty)
        }
    }
    func testPreCancelledTaskMakesZeroRequestsAndZeroCallbacks() async throws {
        try await withHarness(paragraphs: ["P0", "P1"], preCancel: true) { harness, task in
            try await harness.waitUntil("armed before cancel") { $0.preStartWaiting }
            task.cancel(); await harness.armStart()
            do { _ = try await awaitResult(task, harness: harness, label: "pre-cancel"); XCTFail("预取消必须抛 CancellationError") } catch is CancellationError {}
            let snap = await harness.snapshot(); XCTAssertTrue(snap.startedBatches.isEmpty); XCTAssertTrue(snap.callbacks.isEmpty)
        }
    }
    func testInFlightCancellationPropagatesToDataTaskWithoutPostCancelCallbacks() async throws {
        let paragraphs = (0..<18).map { "P\($0)" }
        try await withHarness(gatedBatches: [0, 6, 12], paragraphs: paragraphs, concurrency: 2) { harness, task in
            try await harness.waitUntil("initial 2 active") { $0.startedBatches.count == 2 }
            await harness.releaseGate(.request(0))
            try await harness.waitUntil("0 done & 6/12 in flight") { $0.callbacksFinished == 1 && Set($0.startedBatches) == [0, 6, 12] }
            task.cancel()
            do { _ = try await awaitResult(task, harness: harness, label: "in-flight cancel"); XCTFail("运行中取消必须抛 CancellationError") } catch is CancellationError {}
            let final = await harness.snapshot(); XCTAssertEqual(Set(final.cancelledBatches), [6, 12]); XCTAssertEqual(final.callbacks.map(\.startIndex), [0])
        }
    }
    func testBatchFailureCancelsSiblingsWithoutPostFailureCallbacks() async throws {
        let paragraphs = (0..<24).map { "P\($0)" }
        try await withHarness(gatedBatches: [0, 6, 12, 18], batchFailures: [6: 500], paragraphs: paragraphs, concurrency: 3) { harness, task in
            try await harness.waitUntil("3 siblings in flight") { $0.startedBatches.count == 3 }
            await harness.releaseGate(.request(6))
            do { _ = try await awaitResult(task, harness: harness, label: "fail-fast"); XCTFail("HTTP 500 必须 fail-fast 抛出") } catch let error as LLMError { XCTAssertEqual(error, .badStatus(500)) }
            let final = await harness.snapshot()
            XCTAssertEqual(Set(final.cancelledBatches), [0, 12]); XCTAssertEqual(Set(final.startedBatches), [0, 6, 12]); XCTAssertTrue(final.callbacks.isEmpty)
        }
    }
}
