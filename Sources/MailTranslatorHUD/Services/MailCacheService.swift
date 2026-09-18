import Foundation

/// 线程安全的邮件翻译 LRU 内存缓存服务
/// 用于在用户切换已翻译过的邮件时实现 0 毫秒秒开，杜绝重复的大模型调用与网络开销
public final class MailCacheService: @unchecked Sendable {
    public static let shared = MailCacheService()

    private let lock = NSLock()
    private let maxCapacity: Int
    private var cache: [String: CacheEntry] = [:]
    private var order: [String] = []

    private struct CacheEntry {
        let message: EmailMessage
        let targetLanguage: TargetLanguage
        let timestamp: Date
    }

    public init(maxCapacity: Int = 40) {
        self.maxCapacity = maxCapacity
    }

    /// 根据邮件唯一标识（或正文内容哈希）与目标语言生成缓存 Key
    public static func makeCacheKey(mailId: String, content: String, targetLang: TargetLanguage) -> String {
        let hashValue = content.hashValue
        return "\(mailId)_\(hashValue)_\(targetLang.rawValue)"
    }

    /// 尝试读取已翻译的邮件对象
    public func get(key: String) -> EmailMessage? {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = cache[key] else {
            return nil
        }

        // 移到最新访问位置 (LRU)
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
            order.append(key)
        }

        return entry.message
    }

    /// 保存已翻译（或部分已翻译）的邮件对象
    public func set(key: String, message: EmailMessage, targetLang: TargetLanguage) {
        lock.lock()
        defer { lock.unlock() }

        if cache[key] != nil {
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
        } else if order.count >= maxCapacity {
            // 淘汰最久未访问的条目
            let oldestKey = order.removeFirst()
            cache.removeValue(forKey: oldestKey)
        }

        order.append(key)
        cache[key] = CacheEntry(message: message, targetLanguage: targetLang, timestamp: Date())
    }

    /// 清空所有缓存
    public func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        cache.removeAll()
        order.removeAll()
    }
}
