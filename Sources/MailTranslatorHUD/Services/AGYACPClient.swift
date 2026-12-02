import Foundation

/// 本机 Antigravity CLI 的 ACP（Agent Client Protocol）常驻客户端。
///
/// 旧实现按段启动 `agy -p ...` 子进程：冷启动昂贵、并发多个进程时容易撞本地会话状态。
/// ACP 是 stdio JSON-RPC（每行一个 JSON 对象，LF 结尾）：进程只启动一次，握手 → 建会话 →
/// 切模型 → 发提示，文本增量由 `session/update` 通知送达。协议编解码做成纯函数，
/// 让单元测试不需要启动真实的 `agy`。
public final class AGYACPClient: @unchecked Sendable {
    public static let shared = AGYACPClient()

    /// 连接已就绪且没有在途任务时，后续 prompt 必须复用同一进程 / session。
    public static func shouldReuseExistingProcess(hasActiveJob: Bool, queueIsEmpty: Bool, isReady: Bool, hasSession: Bool) -> Bool {
        !hasActiveJob && queueIsEmpty && isReady && hasSession
    }

    /// 1 / 2 固定给 initialize 与 session/new，业务请求从 3 起。
    public static let firstBusinessRequestID = 3

    /// 握手阶段保留的 id；业务响应绝不能落进这两个分支。
    public static func isBootstrapRequestID(_ id: Int) -> Bool { id < firstBusinessRequestID }

    // MARK: - 协议错误

    public enum ProtocolError: Error, LocalizedError, Equatable {
        case rpcError(code: Int, message: String)
        case connectionClosed
        case malformedLine(String)
        case invalidResponse(String)
        case noResult

        public var errorDescription: String? {
            switch self {
            case .rpcError(let code, let message):
                return "AGy ACP 返回错误 (\(code)): \(message)"
            case .connectionClosed:
                return "AGy ACP 进程已退出或连接断开"
            case .malformedLine(let line):
                return "AGy ACP 输出了无法解析的行: \(line.prefix(200))"
            case .invalidResponse(let detail):
                return "AGy ACP 响应无效: \(detail)"
            case .noResult:
                return "AGy ACP 未返回任何结果"
            }
        }
    }

    // MARK: - 纯协议层（可单测）

    /// JSON-RPC 请求行（尾部带 LF）。
    public static func requestLine(id: Int, method: String, params: [String: Any]) -> String {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
              let line = String(data: data, encoding: .utf8) else { return "" }
        return line + "\n"
    }

    /// `initialize` 请求行（含协议版本与 fs capabilities）。
    public static func initializeLine(id: Int) -> String {
        requestLine(id: id, method: "initialize", params: [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false]]
        ])
    }

    /// 已初始化的通知行。
    public static func initializedLine() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": [String: Any]()
        ] as [String: Any]),
              let line = String(data: data, encoding: .utf8) else { return "" }
        return line + "\n"
    }

    /// 一行 NDJSON 解析后的协议事件。
    public enum StreamEvent {
        case response(id: Int, result: [String: Any]?, error: [String: Any]?)
        case messageChunk(String)
        case notification(String)
        case malformed(String)
    }

    /// 把一行 NDJSON 解析成协议事件。纯函数，测试直接喂字符串。
    public static func parseLine(_ rawLine: String) -> StreamEvent {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty,
              let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["jsonrpc"] as? String == "2.0" else {
            return .malformed(rawLine)
        }

        if let id = object["id"] as? Int {
            return .response(
                id: id,
                result: object["result"] as? [String: Any],
                error: object["error"] as? [String: Any]
            )
        }

        guard let method = object["method"] as? String else { return .malformed(rawLine) }
        if method == "session/update",
           let params = object["params"] as? [String: Any],
           let update = params["update"] as? [String: Any],
           let kind = update["sessionUpdate"] as? String,
           kind == "agent_message_chunk",
           let content = update["content"] as? [String: Any],
           let text = content["text"] as? String {
            return .messageChunk(text)
        }
        return .notification(method)
    }

    /// JSON-RPC 错误对象 → `ProtocolError`；纯函数。
    public static func rpcError(from error: [String: Any]) -> ProtocolError {
        let code = (error["code"] as? Int) ?? -1
        let message = (error["message"] as? String)
            ?? (error["data"] as? String)
            ?? "未知错误"
        return .rpcError(code: code, message: message)
    }

    /// 从终态 result 里取文本（`text` / `response` 兼容）；没有增量时作为兜底。
    public static func resultText(_ result: [String: Any]) -> String? {
        if let text = result["text"] as? String { return text }
        if let response = result["response"] as? String { return response }
        return nil
    }

    /// 把连续的文本片段归约成最终文本（纯函数，测试可验证顺序与拼接）。
    public static func appendingChunk(_ accumulated: inout String, _ chunk: String) {
        accumulated.append(chunk)
    }

    /// 把一组 chunk 拼成完整文本（纯函数）。
    public static func accumulatedText(_ chunks: [String]) -> String {
        var text = ""
        for chunk in chunks { appendingChunk(&text, chunk) }
        return text
    }

    // MARK: - 请求状态

    private struct PromptJob {
        let id: Int
        let text: String
        let model: String?
        let executable: String
        let continuation: CheckedContinuation<String, Error>
        var accumulated: String = ""
        var sessionID: String?
        var promptRequestID: Int?
    }

    private enum Phase {
        case idle
        case starting
        case handshake
        case ready
    }

    private let lock = NSLock()
    private var process: Process?
    private var stdin: FileHandle?
    private var stdout: FileHandle?
    private var stderr: FileHandle?
    private var nextID = AGYACPClient.firstBusinessRequestID
    private var phase: Phase = .idle
    private var sessionID: String?
    private var launchFailure: Error?
    private var active: PromptJob?
    private var queue: [PromptJob] = []
    /// set_model 的 id → 该 prompt 真正使用的 session/prompt id
    private var modelRequestToPromptID: [Int: Int] = [:]
    private var generation: Int = 0
    /// stdout 的 NDJSON 行缓冲：一次 readabilityHandler 回调可能包含多行 + 半行
    private var stdoutBuffer = Data()

    private init() {}

    deinit {
        lock.lock()
        let p = process
        lock.unlock()
        p?.terminationHandler = nil
        if p?.isRunning == true { p?.terminate() }
    }

    // MARK: - 公共 API

    /// 在常驻 ACP session 里发一次 prompt，返回文本增量的累积结果。
    /// `customExecutable` 为空时自动探测本机 agy；同一实例的 prompt 严格串行。
    public func prompt(
        _ text: String,
        model: String?,
        customExecutable: String? = nil
    ) async throws -> String {
        let executable = Self.resolveExecutable(customExecutable)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                enqueue(text: text, model: model, executable: executable, continuation: cont)
            }
        } onCancel: {
            cancelActivePrompt()
        }
    }

    /// 结束当前会话与进程；下次 prompt 会重新启动。
    public func reset() {
        lock.lock()
        generation += 1
        let p = process
        lock.unlock()
        p?.terminationHandler = nil
        if p?.isRunning == true { p?.terminate() }
        failAll(ProtocolError.connectionClosed)
    }

    /// 解析可执行文件：显式路径优先，其次自动探测，最后退回 PATH 里的 `agy`。
    public static func resolveExecutable(_ custom: String?) -> String {
        if let custom, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (custom as NSString).expandingTildeInPath
        }
        if let detected = AppSettings.detectLocalAGyPath() { return detected }
        return "agy"
    }

    // MARK: - 串行队列

    private func enqueue(
        text: String,
        model: String?,
        executable: String,
        continuation: CheckedContinuation<String, Error>
    ) {
        lock.lock()
        if let failure = launchFailure {
            lock.unlock()
            continuation.resume(throwing: failure)
            return
        }
        let job = PromptJob(
            id: allocateIDLocked(),
            text: text,
            model: model,
            executable: executable,
            continuation: continuation
        )
        let canReuse = Self.shouldReuseExistingProcess(
            hasActiveJob: active != nil,
            queueIsEmpty: queue.isEmpty,
            isReady: phase == .ready,
            hasSession: sessionID != nil
        )
        let shouldStart = active == nil && queue.isEmpty && !canReuse
        if canReuse {
            active = job
            let sid = sessionID!
            let gen = generation
            lock.unlock()
            sendPrompt(job, session: sid, generation: gen)
        } else if shouldStart {
            active = job
            lock.unlock()
            startProcess(for: job)
        } else {
            queue.append(job)
            lock.unlock()
        }
    }

    private func startNextIfNeeded(generation gen: Int) {
        lock.lock()
        guard active == nil, !queue.isEmpty, phase == .ready, let sid = sessionID, launchFailure == nil else {
            lock.unlock()
            return
        }
        let job = queue.removeFirst()
        lock.unlock()
        sendPrompt(job, session: sid, generation: gen)
    }

    private func cancelActivePrompt() {
        lock.lock()
        guard let job = active, let session = sessionID, let input = stdin else {
            lock.unlock()
            return
        }
        active = nil
        lock.unlock()
        let line = Self.requestLine(
            id: allocateIDIgnoringLock(),
            method: "session/cancel",
            params: ["sessionId": session]
        )
        if let data = line.data(using: .utf8) { try? input.write(contentsOf: data) }
        job.continuation.resume(throwing: CancellationError())
        startNextIfNeeded(generation: generation)
    }

    private func failAll(_ error: Error) {
        lock.lock()
        let jobs = ([active] + queue).compactMap { $0 }
        active = nil
        queue.removeAll()
        modelRequestToPromptID.removeAll()
        lock.unlock()
        for job in jobs { job.continuation.resume(throwing: error) }
    }

    // MARK: - 进程生命周期

    private func startProcess(for job: PromptJob) {
        let executable = job.executable
        guard FileManager.default.isExecutableFile(atPath: executable) || executable == "agy" else {
            let error = NSError(
                domain: "AGYACPClient",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "在路径 '\(executable)' 未找到可执行的 agy 工具，请检查安装或偏好设置中的路径。"]
            )
            lock.lock()
            phase = .idle
            launchFailure = error
            lock.unlock()
            failAll(error)
            return
        }

        let task = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        if executable.contains("/") {
            task.executableURL = URL(fileURLWithPath: executable)
            task.arguments = ["acp", "--dangerously-skip-permissions", "--disable-telemetry"]
        } else {
            task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            task.arguments = [executable, "acp", "--dangerously-skip-permissions", "--disable-telemetry"]
        }

        var env = ProcessInfo.processInfo.environment
        let home = env["HOME"] ?? ("~" as NSString).expandingTildeInPath
        let searchPaths = [
            "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ]
        env["PATH"] = (searchPaths + [env["PATH"] ?? ""]).joined(separator: ":")
        task.environment = env
        task.standardInput = inPipe
        task.standardOutput = outPipe
        task.standardError = errPipe

        do {
            try task.run()
        } catch {
            lock.lock()
            phase = .idle
            launchFailure = error
            lock.unlock()
            failAll(error)
            return
        }

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let inHandle = inPipe.fileHandleForWriting
        lock.lock()
        process = task
        stdin = inHandle
        stdout = outHandle
        stderr = errHandle
        phase = .handshake
        let gen = generation
        lock.unlock()

        // stderr 必须 drain：ACP 进程的诊断输出写满 pipe 会阻塞整个会话。
        errHandle.readabilityHandler = { handle in
            _ = handle.availableData
        }
        outHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.handleStdout(data, generation: gen)
        }
        task.terminationHandler = { [weak self] _ in
            self?.handleTermination(generation: gen)
        }

        send(Self.initializeLine(id: 1), stdin: inHandle, generation: gen)
    }

    // MARK: - 响应路由

    /// 把数据追加到行缓冲并按 LF 切出完整行；半行留到下次回调。
    public static func splitLines(buffer: inout Data, newData: Data) -> [String] {
        buffer.append(newData)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.prefix(upTo: newline)
            lines.append(String(decoding: lineData, as: UTF8.self))
            buffer = buffer.suffix(from: buffer.index(after: newline))
        }
        return lines
    }

    private func handleStdout(_ data: Data, generation gen: Int) {
        lock.lock()
        let lines = Self.splitLines(buffer: &stdoutBuffer, newData: data)
        lock.unlock()
        for line in lines {
            switch Self.parseLine(line) {
            case .response(let id, let result, let error):
                handleResponse(id: id, result: result, error: error, generation: gen)
            case .messageChunk(let text):
                lock.lock()
                if var job = active {
                    Self.appendingChunk(&job.accumulated, text)
                    active = job
                }
                lock.unlock()
            case .notification, .malformed:
                break
            }
        }
    }

    private func handleResponse(id: Int, result: [String: Any]?, error: [String: Any]?, generation gen: Int) {
        if let error {
            handleFailure(Self.rpcError(from: error), requestID: id, generation: gen)
            return
        }

        // 1. initialize → 发 initialized 通知 + session/new
        if id == 1 {
            guard let stdin else { return }
            send(Self.initializedLine(), stdin: stdin, generation: gen)
            send(
                Self.requestLine(id: 2, method: "session/new", params: [
                    "cwd": FileManager.default.currentDirectoryPath,
                    "mcpServers": [String]()
                ]),
                stdin: stdin,
                generation: gen
            )
            return
        }

        // 2. session/new → 记住 sessionId，就绪，发第一个 prompt
        if id == 2 {
            guard let result, let sid = result["sessionId"] as? String else {
                handleFailure(ProtocolError.invalidResponse("session/new 未返回 sessionId"), requestID: id, generation: gen)
                return
            }
            lock.lock()
            sessionID = sid
            phase = .ready
            launchFailure = nil
            lock.unlock()
            startNextIfNeeded(generation: gen)
            return
        }

        // 3. session/set_model 的响应 → 发真正的 prompt
        lock.lock()
        let modelPromptID = modelRequestToPromptID.removeValue(forKey: id)
        let modelJob = active
        let modelInput = stdin
        lock.unlock()
        if let promptID = modelPromptID, let job = modelJob, job.promptRequestID == promptID, let modelInput {
            send(promptLine(id: promptID, session: job.sessionID ?? "", text: job.text), stdin: modelInput, generation: gen)
            return
        }

        // 4. session/prompt 的终态响应 → 完成当前 job，排下一个
        lock.lock()
        guard let job = active, job.promptRequestID == id else { lock.unlock(); return }
        active = nil
        lock.unlock()
        let text = job.accumulated.isEmpty
            ? (result.flatMap(Self.resultText) ?? "")
            : job.accumulated
        job.continuation.resume(returning: text)
        startNextIfNeeded(generation: gen)
    }

    private func handleFailure(_ error: Error, requestID id: Int, generation gen: Int) {
        lock.lock()
        let isBootstrap = Self.isBootstrapRequestID(id)
        if isBootstrap {
            phase = .idle
            launchFailure = error
        }
        var failedJobs: [PromptJob] = []
        if isBootstrap {
            failedJobs = ([active] + queue).compactMap { $0 }
            active = nil
            queue.removeAll()
            modelRequestToPromptID.removeAll()
        } else if let job = active,
                  job.promptRequestID == id || modelRequestToPromptID.values.contains(id) {
            failedJobs = [job]
            active = nil
            modelRequestToPromptID.removeAll()
        }
        lock.unlock()
        for job in failedJobs { job.continuation.resume(throwing: error) }
        if !isBootstrap { startNextIfNeeded(generation: gen) }
    }

    private func handleTermination(generation gen: Int) {
        lock.lock()
        let isCurrent = generation == self.generation
        if isCurrent {
            process?.terminationHandler = nil
            process = nil
            stdin = nil
            stdout?.readabilityHandler = nil
            stderr?.readabilityHandler = nil
            stdout = nil
            stderr = nil
            stdoutBuffer = Data()
            phase = .idle
            sessionID = nil
            launchFailure = nil
            modelRequestToPromptID.removeAll()
        }
        lock.unlock()
        if isCurrent { failAll(ProtocolError.connectionClosed) }
    }

    // MARK: - 发送

    private func sendPrompt(_ job: PromptJob, session: String, generation gen: Int) {
        guard let stdin else { return }
        let promptID = allocateIDIgnoringLock()
        var updated = job
        updated.promptRequestID = promptID
        updated.sessionID = session
        lock.lock()
        active = updated
        lock.unlock()

        if let model = job.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            let modelID = allocateIDIgnoringLock()
            lock.lock()
            modelRequestToPromptID[modelID] = promptID
            lock.unlock()
            send(
                Self.requestLine(id: modelID, method: "session/set_model", params: [
                    "sessionId": session,
                    "modelId": model
                ]),
                stdin: stdin,
                generation: gen
            )
        } else {
            send(promptLine(id: promptID, session: session, text: job.text), stdin: stdin, generation: gen)
        }
    }

    private func promptLine(id: Int, session: String, text: String) -> String {
        Self.requestLine(
            id: id,
            method: "session/prompt",
            params: ["sessionId": session, "prompt": [["type": "text", "text": text]]]
        )
    }

    private func send(_ line: String, stdin: FileHandle, generation gen: Int) {
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        let isCurrent = generation == self.generation
        lock.unlock()
        guard isCurrent else { return }
        try? stdin.write(contentsOf: data)
    }

    // MARK: - id 分配

    private func allocateIDLocked() -> Int {
        let id = nextID
        nextID += 1
        return id
    }

    private func allocateIDIgnoringLock() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return allocateIDLocked()
    }
}
