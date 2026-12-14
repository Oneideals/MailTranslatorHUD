import Foundation

/// 增量 JSON 只产生预览快照；整批解码及段号校验通过之前，预览不能进缓存。
/// 按 UTF-8 字节扫描一次，避免每个 SSE delta 重扫整个邮件。字符串转义内的括号不计深度。
public struct StreamingBatchJSON: Sendable {
    public struct Preview: Sendable, Equatable {
        public let index: Int
        public let text: String
    }
    private var object: [UInt8] = []
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var completed = Set<Int>()
    private var lastPreview: [Int: String] = [:]
    private let expectedCount: Int
    private static let prefix = try! NSRegularExpression(pattern: #"^\{\s*"index"\s*:\s*(\d+)\s*,\s*"text"\s*:\s*""#)

    public init(expectedCount: Int) { self.expectedCount = expectedCount }

    public mutating func append(_ delta: String) throws -> [Preview] {
        var previews: [Preview] = []
        for byte in delta.utf8 {
            if depth >= 2 { object.append(byte) }
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
                continue
            }
            if byte == 34 { inString = true; continue }
            if byte == 123 {
                depth += 1
                if depth == 2 { object = [byte] }
            } else if byte == 125 {
                if depth == 2 {
                    if let item = try? JSONDecoder().decode(BatchTranslationResponse.Item.self, from: Data(object)) {
                        try validate(item.index)
                        guard completed.insert(item.index).inserted else { throw BatchTranslationError.duplicateIndex(item.index) }
                        if lastPreview[item.index] != item.text {
                            lastPreview[item.index] = item.text
                            previews.append(Preview(index: item.index, text: item.text))
                        }
                    }
                    object.removeAll(keepingCapacity: true)
                }
                depth = max(0, depth - 1)
            }
            if object.count > 2_000_000 { throw LLMError.responseTooLarge }
        }
        // 按提示词指定的 index-first 结构出首字；字段被重排时安全地等完整对象。
        if depth == 2, let partial = String(bytes: object, encoding: .utf8),
           let match = Self.prefix.firstMatch(in: partial, range: NSRange(partial.startIndex..., in: partial)),
           let indexRange = Range(match.range(at: 1), in: partial), let index = Int(partial[indexRange]),
           let prefixRange = Range(match.range, in: partial) {
            try validate(index)
            var raw = String(partial[prefixRange.upperBound...])
            // 去掉闭合引号和后续字段，正确跳过转义引号。
            var slash = false
            var end = raw.endIndex
            for position in raw.indices {
                let ch = raw[position]
                if slash { slash = false; continue }
                if ch == "\\" { slash = true }
                else if ch == "\"" { end = position; break }
            }
            raw = String(raw[..<end])
            // 截断的反斜杠、Unicode 转义或 surrogate pair 不得形成替换字符。
            // JSONDecoder 失败时等下一块，不发布无效前缀。
            if let text = try? JSONDecoder().decode(String.self, from: Data(("\"" + raw + "\"").utf8)),
               !text.isEmpty, lastPreview[index] != text {
                lastPreview[index] = text
                previews.append(Preview(index: index, text: text))
            }
        }
        return previews
    }
    private func validate(_ index: Int) throws {
        guard index >= 0, index < expectedCount else {
            throw BatchTranslationError.indexOutOfRange(index: index, expectedCount: expectedCount)
        }
    }
}

/// Foundation 的 AsyncSequence.lines 会跳过空行，不能用于 SSE 事件分帧。
/// 保留 LF / CRLF / CR 边界；等待消费者，false 或取消时停止读取，不启动后台 producer。
enum StreamingLineReader {
    static func consume<Bytes: AsyncSequence>(
        _ bytes: Bytes, onLine: @Sendable (String) async throws -> Bool
    ) async throws where Bytes.Element == UInt8 {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(1024)
        var previousWasCR = false
        var firstLine = true
        try Task.checkCancellation()
        for try await byte in bytes {
            if byte == 10 && previousWasCR {
                previousWasCR = false
                continue
            }
            if byte == 10 || byte == 13 {
                try Task.checkCancellation()
                let line = try decode(buffer, firstLine: firstLine)
                buffer.removeAll(keepingCapacity: true)
                firstLine = false
                previousWasCR = byte == 13
                if try await onLine(line) == false { return }
            } else {
                previousWasCR = false
                buffer.append(byte)
                if buffer.count > 2_000_000 { throw LLMError.responseTooLarge }
                if buffer.count % 1024 == 0 { try Task.checkCancellation() }
            }
        }
        try Task.checkCancellation()
        if !buffer.isEmpty { _ = try await onLine(decode(buffer, firstLine: firstLine)) }
    }

    private static func decode(_ bytes: [UInt8], firstLine: Bool) throws -> String {
        guard var line = String(bytes: bytes, encoding: .utf8) else { throw LLMError.invalidStream }
        if firstLine && line.hasPrefix("\u{feff}") { line.removeFirst() }
        return line
    }
}

/// SSE 的 data 可跨多行，空行结束事件；心跳、event/id/retry 字段不是 JSON。
struct SSEChatDecoder {
    private var dataLines: [String] = []
    private var eventBytes = 0
    private(set) var content = ""
    private(set) var finished = false
    private(set) var receivedEvent = false
    private var stoppedNaturally = false

    mutating func line(_ input: String) throws -> String? {
        let line = input.hasSuffix("\r") ? String(input.dropLast()) : input
        if finished { return nil }
        if line.isEmpty { return try flush() }
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5))
            if value.hasPrefix(" ") { value.removeFirst() }
            eventBytes += value.utf8.count + 1
            if eventBytes > 2_000_000 { throw LLMError.responseTooLarge }
            dataLines.append(value)
        }
        return nil
    }
    mutating func flush() throws -> String? {
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        dataLines.removeAll(keepingCapacity: true)
        eventBytes = 0
        receivedEvent = true
        if payload.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" { finished = true; return nil }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
            throw LLMError.invalidStream
        }
        if json["error"] != nil { throw LLMError.invalidStream }
        guard let choices = json["choices"] as? [[String: Any]] else { throw LLMError.invalidStream }
        // usage-only events are allowed; only choices[index=0] belongs to this output.
        guard let choice = choices.first(where: { ($0["index"] as? Int ?? 0) == 0 }) else { return nil }
        if let reason = choice["finish_reason"] as? String {
            guard reason == "stop" else { throw LLMError.incompleteStream }
            stoppedNaturally = true
            // Some compatible servers keep the connection open and never emit [DONE].
            // The stop event is already terminal; stop consuming after delivering its last delta.
            finished = true
        }
        guard let delta = choice["delta"] as? [String: Any], let text = delta["content"] as? String else { return nil }
        content += text
        if content.utf8.count > 2_000_000 { throw LLMError.responseTooLarge }
        return text.isEmpty ? nil : text
    }
    func checkedContent() throws -> String {
        guard finished || stoppedNaturally else { throw LLMError.incompleteStream }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LLMError.emptyContent }
        return content
    }
}
