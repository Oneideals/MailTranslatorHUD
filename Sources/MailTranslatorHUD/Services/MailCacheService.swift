import Foundation
import CryptoKit

/// 线程安全的邮件翻译双级缓存服务（L1 内存 LRU + L2 磁盘 JSON 文件持久化）
/// 用户切换邮件时实现 0 毫秒秒开，重启应用后历史翻译依然保留，杜绝重复大模型调用与网络开销
public final class MailCacheService: @unchecked Sendable {
    public static let shared = MailCacheService()

    private let lock = NSLock()
    /// 正文和后续摘要按提交顺序持久化，避免旧正文覆盖已生成的摘要。
    private static let diskQueue = DispatchQueue(label: "MailTranslatorHUD.translation-cache", qos: .utility)
    private let maxMemoryCapacity: Int
    private var memoryCache: [String: CacheEntry] = [:]
    private var lruOrder: [String] = []

    public struct DiskCacheRecord: Codable {
        public let mailId: String
        public let targetLanguage: String
        public let cachedAt: Date
        public let message: EmailMessage

        public init(mailId: String, targetLanguage: String, cachedAt: Date = Date(), message: EmailMessage) {
            self.mailId = mailId
            self.targetLanguage = targetLanguage
            self.cachedAt = cachedAt
            self.message = message
        }
    }

    private struct CacheEntry {
        let message: EmailMessage
        let targetLanguage: TargetLanguage
        let timestamp: Date
    }

    /// 磁盘缓存存储目录：~/Library/Caches/com.vibecoding.MailTranslatorHUD/Translations/
    public static let cacheDirectory: URL = {
        let urls = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        let base = urls.first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("com.vibecoding.MailTranslatorHUD/Translations", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    public init(maxMemoryCapacity: Int = 50) {
        self.maxMemoryCapacity = maxMemoryCapacity
    }

    /// 缓存键的字段分隔符：不可见控制字符 U+001F（Unit Separator）。
    /// 用它而不是 "_" 之类的可打印字符，保证字段边界不会被「拼接串恰好相同」绕过
    /// （如 mailId="ab" + content="c" 与 mailId="a" + content="bc" 必须得到不同的键）。
    private static let cacheKeyFieldSeparator = "\u{1f}"

    /// 根据邮件唯一标识、正文完整内容、目标语言与翻译指纹生成安全的 SHA256 唯一缓存 Key（亦作为文件名）
    /// 指纹含 provider / 模型 / 提示词版本，三者任一变化都会换键，旧译文不会被误命中。
    public static func makeCacheKey(
        mailId: String,
        content: String,
        targetLang: TargetLanguage,
        fingerprint: TranslationFingerprint
    ) -> String {
        let raw = [
            mailId,
            content,
            targetLang.rawValue,
            fingerprint.providerRaw,
            fingerprint.model,
            fingerprint.promptVersion,
            fingerprint.endpoint
        ].joined(separator: cacheKeyFieldSeparator)

        if let data = raw.data(using: .utf8) {
            let hash = SHA256.hash(data: data)
            return hash.compactMap { String(format: "%02x", $0) }.joined()
        }
        // UTF-8 编码失败（理论上不会发生）时的兜底键：同样保留全部字段，仍能区分 provider / 模型 / 提示词版本
        return [
            mailId,
            "\(content.hashValue)",
            targetLang.rawValue,
            fingerprint.providerRaw,
            fingerprint.model,
            fingerprint.promptVersion,
            fingerprint.endpoint
        ].joined(separator: "_")
    }

    /// 尝试读取已翻译的邮件对象（先查 L1 内存，未命中查 L2 磁盘）
    public func get(key: String) -> EmailMessage? {
        lock.lock()
        if let entry = memoryCache[key], entry.message.isTranslationComplete {
            // 命中 L1 内存：更新 LRU 顺序
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
                lruOrder.append(key)
            }
            lock.unlock()
            return entry.message
        }
        lock.unlock()

        // 尝试从 L2 磁盘读取
        let fileURL = Self.cacheDirectory.appendingPathComponent("\(key).json")
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let record = try JSONDecoder().decode(DiskCacheRecord.self, from: data)
            guard record.message.isTranslationComplete else { return nil }

            // 回填到 L1 内存
            setMemoryOnly(key: key, message: record.message, targetLang: TargetLanguage(rawValue: record.targetLanguage) ?? .zhHans)
            return record.message
        } catch {
            return nil
        }
    }

    /// 保存已翻译邮件对象（双写：更新 L1 内存 + 异步原子写回 L2 磁盘）
    public func set(key: String, message: EmailMessage, targetLang: TargetLanguage) {
        guard message.isTranslationComplete else { return }
        setMemoryOnly(key: key, message: message, targetLang: targetLang)

        // 异步持久化到磁盘，不阻塞主线程与 UI
        let record = DiskCacheRecord(
            mailId: message.id,
            targetLanguage: targetLang.rawValue,
            cachedAt: Date(),
            message: message
        )
        Self.diskQueue.async {
            let fileURL = Self.cacheDirectory.appendingPathComponent("\(key).json")
            if let data = try? JSONEncoder().encode(record) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    /// 仅写入 L1 内存缓存
    private func setMemoryOnly(key: String, message: EmailMessage, targetLang: TargetLanguage) {
        lock.lock()
        defer { lock.unlock() }

        if memoryCache[key] != nil {
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
        } else if lruOrder.count >= maxMemoryCapacity {
            let oldestKey = lruOrder.removeFirst()
            memoryCache.removeValue(forKey: oldestKey)
        }

        lruOrder.append(key)
        memoryCache[key] = CacheEntry(message: message, targetLanguage: targetLang, timestamp: Date())
    }

    /// 删除指定邮件的缓存（内存与磁盘同步删除，用于点击刷新时覆盖）
    public func delete(key: String) {
        lock.lock()
        memoryCache.removeValue(forKey: key)
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lock.unlock()

        Self.diskQueue.sync {
            let fileURL = Self.cacheDirectory.appendingPathComponent("\(key).json")
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// 清空所有缓存（清空内存 + 清除磁盘 Translations 目录下全部文件）
    public func clearAll() {
        lock.lock()
        memoryCache.removeAll()
        lruOrder.removeAll()
        lock.unlock()

        Self.diskQueue.sync {
            let dir = Self.cacheDirectory
            if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "json" {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        ParagraphTranslationCache.shared.clear()
    }

    /// 统计磁盘缓存用量与文件数量
    public func calculateDiskUsage() -> (count: Int, totalBytes: Int64) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: Self.cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return (0, 0)
        }
        var count = 0
        var totalBytes: Int64 = 0
        for file in files where file.pathExtension == "json" {
            count += 1
            if let attrs = try? file.resourceValues(forKeys: [.fileSizeKey]), let size = attrs.fileSize {
                totalBytes += Int64(size)
            }
        }
        return (count, totalBytes)
    }

    /// 格式化后的磁盘缓存占用文案（如：已缓存 18 封邮件 · 350 KB）
    public func formattedDiskUsage() -> String {
        let (count, bytes) = calculateDiskUsage()
        let paragraphs = ParagraphTranslationCache.shared.diskUsage()
        if count == 0 && paragraphs.count == 0 { return "暂无缓存" }
        let formattedSize = ByteCountFormatter.string(fromByteCount: bytes + paragraphs.totalBytes, countStyle: .file)
        return "已缓存 \(count) 封邮件 / \(paragraphs.count) 段译文 · \(formattedSize)"
    }
}
