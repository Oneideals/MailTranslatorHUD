import Foundation

/// 只保存当前进程探测得到的能力；不会向供应商发额外探测请求，也不记录凭证或正文。
public actor ProviderRuntime {
    public static let shared = ProviderRuntime()
    public struct Capabilities: Sendable {
        public var streaming: Bool? = nil
        public var jsonMode: Bool? = nil
    }
    private struct State {
        var capabilities = Capabilities()
        var expiresAt = Date().addingTimeInterval(600)
        var cooldownUntil = Date.distantPast
        var reducedUntil = Date.distantPast
    }
    private var states: [String: State] = [:]
    private var activeRequests: [String: Int] = [:]

    /// 限流降为一路时，已经排队的批次重试也必须遵守同一个请求许可。
    public func acquire(for key: String, configured: Int) async throws {
        while true {
            try Task.checkCancellation()
            let delay = cooldownRemaining(for: key)
            // 冷却超过单次请求预算时直接报限流，不提前重发或让界面挂起数十分钟。
            if delay > BatchTranslation.requestTimeout { throw LLMError.badStatus(429) }
            if delay <= 0 && activeRequests[key, default: 0] < concurrencyLimit(for: key, configured: configured) {
                activeRequests[key, default: 0] += 1
                return
            }
            try await Task.sleep(nanoseconds: UInt64((delay > 0 ? min(delay, 60) : 0.02) * 1_000_000_000))
        }
    }
    public func release(for key: String) {
        let count = activeRequests[key, default: 0] - 1
        if count <= 0 { activeRequests.removeValue(forKey: key) }
        else { activeRequests[key] = count }
    }
    public init() {}

    public func capabilities(for key: String) -> Capabilities {
        guard let state = states[key], state.expiresAt > Date() else { return Capabilities() }
        return state.capabilities
    }
    public func recordStreaming(_ supported: Bool, for key: String) {
        prune()
        var state = states[key] ?? State()
        state.capabilities.streaming = supported
        state.expiresAt = Date().addingTimeInterval(600)
        states[key] = state
    }
    public func recordJSONMode(_ supported: Bool, for key: String) {
        prune()
        var state = states[key] ?? State()
        state.capabilities.jsonMode = supported
        state.expiresAt = Date().addingTimeInterval(600)
        states[key] = state
    }
    public func recordRateLimit(for key: String, retryAfter: String?) {
        var delay = 0.5
        if let retryAfter, let seconds = Double(retryAfter), seconds.isFinite {
            delay = max(0, min(3600, seconds))
        } else if let retryAfter {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
            if let date = formatter.date(from: retryAfter) { delay = max(0, min(3600, date.timeIntervalSinceNow)) }
        }
        var state = states[key] ?? State()
        state.cooldownUntil = max(state.cooldownUntil, Date().addingTimeInterval(delay))
        state.reducedUntil = Date().addingTimeInterval(max(60, delay))
        states[key] = state
    }
    public func concurrencyLimit(for key: String, configured: Int) -> Int {
        if let state = states[key], state.reducedUntil > Date() { return 1 }
        return min(4, max(1, configured))
    }
    public func cooldownRemaining(for key: String) -> TimeInterval {
        max(0, states[key]?.cooldownUntil.timeIntervalSinceNow ?? 0)
    }
    public func waitUntilReady(for key: String) async throws {
        while true {
            try Task.checkCancellation()
            let delay = cooldownRemaining(for: key)
            if delay <= 0 { return }
            try await Task.sleep(nanoseconds: UInt64(min(delay, 60) * 1_000_000_000))
        }
    }
    private func prune() {
        if states.count > 128 {
            states = states.filter { $0.value.expiresAt > Date() || $0.value.reducedUntil > Date() }
            if states.count > 128 { states.removeValue(forKey: states.keys.sorted().first ?? "") }
        }
    }
}
