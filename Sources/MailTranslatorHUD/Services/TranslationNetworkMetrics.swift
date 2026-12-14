import Foundation

/// 只记录时间、连接复用与协议，不记录 URL、邮件、响应正文或 Authorization。
final class TranslationNetworkMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let transaction = metrics.transactionMetrics.last else { return }
        NSLog("[TranslationNetwork] reused=%d protocol=%@ dns_ms=%.1f connect_ms=%.1f tls_ms=%.1f ttfb_ms=%.1f total_ms=%.1f",
              transaction.isReusedConnection ? 1 : 0, transaction.networkProtocolName ?? "unknown",
              Self.milliseconds(transaction.domainLookupStartDate, transaction.domainLookupEndDate),
              Self.milliseconds(transaction.connectStartDate, transaction.connectEndDate),
              Self.milliseconds(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate),
              Self.milliseconds(transaction.requestStartDate, transaction.responseStartDate),
              metrics.taskInterval.duration * 1000)
    }
    static func milliseconds(_ start: Date?, _ end: Date?) -> Double {
        guard let start, let end else { return -1 }
        return max(0, end.timeIntervalSince(start) * 1000)
    }
}
