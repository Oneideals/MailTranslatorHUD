import Foundation
import XCTest
@testable import MailTranslatorHUD

enum Stage2Fixtures {
    static func config(mode: TranslationStreamingMode = .disabled, cache: Bool = false,
                       firstScreen: Bool = true, concurrency: Int = 2, model: String = UUID().uuidString) -> TranslationConfig {
        TranslationConfig(provider: .custom, apiEndpoint: "https://translator.invalid/v1", apiKey: "test-key",
                          modelName: model, maxConcurrentRequests: concurrency, streamingMode: mode,
                          prioritizeFirstScreen: firstScreen, useParagraphCache: cache)
    }
    static func http(_ request: URLRequest, status: Int = 200, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
    }
    static func envelope(_ text: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": text]]]])
    }
    static func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }
    static func paragraphs(_ request: URLRequest) throws -> [String] {
        let json = try body(request)
        let prompt = try XCTUnwrap((json["messages"] as? [[String: String]])?.last?["content"])
        let block = prompt.components(separatedBy: "【待翻译段落】").last!
        return block.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: ". ")
            guard parts.count >= 2, Int(parts[0]) != nil else { return nil }
            return parts.dropFirst().joined(separator: ". ")
        }
    }
    static func batchResponse(_ request: URLRequest) throws -> (Data, URLResponse) {
        let items = try paragraphs(request).enumerated().map { ["index": $0.offset, "text": "T-" + $0.element] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: ["translations": items])
        return (try envelope(String(decoding: data, as: UTF8.self)), http(request))
    }
    static func event(_ text: String? = nil, reason: String? = nil, index: Int = 0) throws -> String {
        var choice: [String: Any] = ["index": index, "delta": text.map { ["content": $0] } ?? [:]]
        if let reason { choice["finish_reason"] = reason }
        let data = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
        return "data: " + String(decoding: data, as: UTF8.self)
    }
}

final class Stage2Log: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ value: String) { lock.lock(); defer { lock.unlock() }; storage.append(value) }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

actor Stage2Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { opened = true; for waiter in waiters { waiter.resume() }; waiters.removeAll() }
}
