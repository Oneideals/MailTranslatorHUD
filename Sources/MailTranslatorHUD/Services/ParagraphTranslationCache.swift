import Foundation
import CryptoKit

/// Thread-safe two-level paragraph translation cache (L1 in-memory LRU + L2 JSON disk persistence).
///
/// Design invariants:
/// - Keys are validated as 64 ASCII hexadecimal characters before any memory or disk access.
/// - Memory mutations and asynchronous disk write/delete enqueues happen atomically under `stateLock`.
/// - `remove(key:)` and `clear()` wait for all earlier enqueued disk operations and advance
///   generation counters so in-flight writes or concurrent `get(key:)` disk reads cannot resurrect
///   removed or stale entries.
/// - `diskQueue` tasks never block waiting on each other and `stateLock` is never held across
///   `diskQueue.sync` or `DispatchWorkItem.wait()`, preventing deadlocks.
public final class ParagraphTranslationCache: @unchecked Sendable {
    public static let shared = ParagraphTranslationCache()

    /// Dedicated disk cache directory under `MailCacheService.cacheDirectory/Paragraphs/`.
    public static let cacheDirectory: URL = MailCacheService.cacheDirectory
        .appendingPathComponent("Paragraphs", isDirectory: true)

    private struct DiskRecord: Codable {
        let text: String
        let cachedAt: Date
        let sequence: UInt64?
    }

    private struct DiskEntryMetadata {
        let cachedAt: Date
        let sequence: UInt64
    }

    private enum DiskReadResult {
        case hit(text: String, expiresAt: Date)
        case miss
    }

    private final class LRUNode {
        let key: String
        var text: String
        var expiresAt: Date
        weak var prev: LRUNode?
        var next: LRUNode?

        init(key: String, text: String, expiresAt: Date) {
            self.key = key
            self.text = text
            self.expiresAt = expiresAt
        }
    }

    private static let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)

    private let stateLock = NSLock()
    private let diskQueue: DispatchQueue
    private let directoryURL: URL
    private let maxMemoryEntries: Int
    private let maxDiskEntries: Int
    private let lifetime: TimeInterval
    private let diskEnabled: Bool

    // Protected by `stateLock`
    private var nodesByKey: [String: LRUNode] = [:]
    private var lruHead: LRUNode?
    private var lruTail: LRUNode?
    private var globalClearGeneration: UInt64 = 0
    private var nextMutationGeneration: UInt64 = 0
    private var keyMutationGeneration: [String: UInt64] = [:]
    private var pendingKeyOps: [String: Int] = [:]

    // Accessed exclusively on `diskQueue`
    private var diskIndex: [String: DiskEntryMetadata] = [:]
    private var nextDiskSequence: UInt64 = 0
    private var didReconcileDisk = false

    /// Initializes a paragraph translation cache.
    ///
    /// - Parameters:
    ///   - directory: Dedicated directory for JSON cache files. Defaults to `cacheDirectory`.
    ///   - maxMemoryEntries: Maximum number of entries in L1 memory LRU. Values `<= 0` disable L1 memory caching.
    ///   - maxDiskEntries: Maximum number of persisted entries on disk. Values `<= 0` disable L2 disk caching.
    ///   - lifetime: Entry time-to-live in seconds (default 30 days). Values `<= 0` or non-finite treat all entries as expired.
    public init(
        directory: URL = ParagraphTranslationCache.cacheDirectory,
        maxMemoryEntries: Int = 500,
        maxDiskEntries: Int = 2000,
        lifetime: TimeInterval = 30 * 86400
    ) {
        self.directoryURL = directory.standardizedFileURL
        self.maxMemoryEntries = max(0, maxMemoryEntries)
        self.maxDiskEntries = max(0, maxDiskEntries)
        self.lifetime = (lifetime.isFinite && lifetime > 0) ? lifetime : 0
        self.diskQueue = DispatchQueue(
            label: "MailTranslatorHUD.paragraph-translation-cache.\(UUID().uuidString)",
            qos: .utility
        )

        if self.maxDiskEntries > 0 {
            self.diskEnabled = Self.prepareDirectoryIfSafe(self.directoryURL)
        } else {
            self.diskEnabled = false
        }

        if self.diskEnabled {
            self.diskQueue.async { [self] in
                self.reconcileDiskIfNeeded()
            }
        }
    }

    /// Generates a deterministic 64-character lowercase hexadecimal SHA256 cache key.
    ///
    /// All input dimensions are length-prefixed in UTF-8 so field boundaries cannot collide.
    /// API keys and secrets are excluded.
    public static func makeKey(
        original: String,
        context: String,
        targetLang: TargetLanguage,
        config: TranslationConfig
    ) -> String {
        let fingerprint = TranslationFingerprint(config: config)
        let normalizedEndpoint = normalizedChatEndpoint(for: config)

        var hasher = SHA256()
        updateHasher(&hasher, with: original)
        updateHasher(&hasher, with: context)
        updateHasher(&hasher, with: targetLang.rawValue)
        updateHasher(&hasher, with: normalizedEndpoint)
        updateHasher(&hasher, with: config.provider.rawValue)
        updateHasher(&hasher, with: config.modelName)
        updateHasher(&hasher, with: fingerprint.promptVersion)
        return hexString(from: hasher.finalize())
    }

    /// Reads a cached translation for `key` (checking L1 memory first, then L2 disk).
    ///
    /// Malformed keys, expired entries, and disk corruption or I/O errors return `nil`.
    public func get(key: String) -> String? {
        guard let canonicalKey = Self.canonicalValidatedKey(key) else { return nil }
        guard lifetime > 0 else { return nil }

        let now = Date()

        stateLock.lock()
        if let node = nodesByKey[canonicalKey] {
            if now >= node.expiresAt {
                detachLRUNode(node)
                nodesByKey.removeValue(forKey: canonicalKey)
                nextMutationGeneration &+= 1
                let expireGen = nextMutationGeneration
                keyMutationGeneration[canonicalKey] = expireGen

                if diskEnabled && maxDiskEntries > 0 {
                    let clearGen = globalClearGeneration
                    pendingKeyOps[canonicalKey, default: 0] += 1
                    diskQueue.async { [self] in
                        self.performDiskDelete(
                            key: canonicalKey,
                            expectedClearGeneration: clearGen,
                            expectedKeyGeneration: expireGen
                        )
                    }
                } else {
                    cleanupKeyTrackingIfIdleLocked(for: canonicalKey)
                }
                stateLock.unlock()
                return nil
            }

            moveToHead(node)
            let hitText = node.text
            stateLock.unlock()
            return hitText
        }

        guard diskEnabled && maxDiskEntries > 0 else {
            stateLock.unlock()
            return nil
        }

        let startClearGen = globalClearGeneration
        let startKeyGen = keyMutationGeneration[canonicalKey] ?? 0
        pendingKeyOps[canonicalKey, default: 0] += 1
        stateLock.unlock()

        let diskResult: DiskReadResult = diskQueue.sync { [self] in
            self.reconcileDiskIfNeeded()
            return self.readDiskRecord(key: canonicalKey, now: Date())
        }

        stateLock.lock()
        defer {
            if globalClearGeneration == startClearGen {
                decrementPendingOpLocked(for: canonicalKey)
            }
            stateLock.unlock()
        }

        guard globalClearGeneration == startClearGen else {
            return nil
        }

        let currentKeyGen = keyMutationGeneration[canonicalKey] ?? 0
        if currentKeyGen != startKeyGen {
            if let currentNode = nodesByKey[canonicalKey], Date() < currentNode.expiresAt {
                moveToHead(currentNode)
                return currentNode.text
            }
            return nil
        }

        switch diskResult {
        case .hit(let text, let expiresAt):
            guard Date() < expiresAt else { return nil }
            if maxMemoryEntries > 0 {
                insertIntoMemoryLocked(key: canonicalKey, text: text, expiresAt: expiresAt)
            }
            return text
        case .miss:
            return nil
        }
    }

    /// Stores a translated paragraph in L1 memory (when enabled) and schedules an asynchronous
    /// atomic L2 JSON write on the serial disk queue.
    ///
    /// Malformed keys and empty or whitespace-only text are ignored.
    public func set(key: String, text: String) {
        guard let canonicalKey = Self.canonicalValidatedKey(key) else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard lifetime > 0 else { return }

        let now = Date()
        let expiresAt = now.addingTimeInterval(lifetime)

        stateLock.lock()
        if maxMemoryEntries > 0 {
            insertIntoMemoryLocked(key: canonicalKey, text: text, expiresAt: expiresAt)
        }

        nextMutationGeneration &+= 1
        let mutationGen = nextMutationGeneration
        keyMutationGeneration[canonicalKey] = mutationGen

        if diskEnabled && maxDiskEntries > 0 {
            let clearGen = globalClearGeneration
            pendingKeyOps[canonicalKey, default: 0] += 1
            diskQueue.async { [self] in
                self.performDiskWrite(
                    key: canonicalKey,
                    text: text,
                    cachedAt: now,
                    expectedClearGeneration: clearGen,
                    expectedKeyGeneration: mutationGen
                )
            }
        } else {
            cleanupKeyTrackingIfIdleLocked(for: canonicalKey)
        }
        stateLock.unlock()
    }

    /// Removes `key` from memory and waits until earlier enqueued disk operations and the
    /// removal on disk have completed, preventing stale writes from resurrecting the entry.
    public func remove(key: String) {
        guard let canonicalKey = Self.canonicalValidatedKey(key) else { return }

        stateLock.lock()
        if let existing = nodesByKey.removeValue(forKey: canonicalKey) {
            detachLRUNode(existing)
        }

        nextMutationGeneration &+= 1
        let removeGen = nextMutationGeneration
        keyMutationGeneration[canonicalKey] = removeGen

        let clearGen = globalClearGeneration
        pendingKeyOps[canonicalKey, default: 0] += 1

        let workItem = DispatchWorkItem { [self] in
            self.performDiskDelete(
                key: canonicalKey,
                expectedClearGeneration: clearGen,
                expectedKeyGeneration: removeGen
            )
        }
        diskQueue.async(execute: workItem)
        stateLock.unlock()

        workItem.wait()
    }

    /// Removes all entries from memory and waits until earlier enqueued disk operations and the
    /// directory clear have completed, preventing stale writes from resurrecting cleared entries.
    public func clear() {
        stateLock.lock()
        nodesByKey.removeAll()
        lruHead = nil
        lruTail = nil

        globalClearGeneration &+= 1
        let targetClearGen = globalClearGeneration
        keyMutationGeneration.removeAll()
        pendingKeyOps.removeAll()

        let workItem = DispatchWorkItem { [self] in
            self.performDiskClear(expectedClearGeneration: targetClearGen)
        }
        diskQueue.async(execute: workItem)
        stateLock.unlock()

        workItem.wait()
    }

    /// Returns the number of persisted cache entry files and their combined byte size.
    ///
    /// **Synchronization semantics:** This method executes synchronously on the internal serial
    /// `diskQueue` (`diskQueue.sync`), which flushes all previously enqueued asynchronous disk writes,
    /// startup reconciliation/trimming, and deletions before scanning the cache directory. Callers
    /// and tests may rely on `diskUsage()` as a deterministic flush barrier.
    public func diskUsage() -> (count: Int, totalBytes: Int64) {
        guard diskEnabled, maxDiskEntries > 0 else { return (0, 0) }
        return diskQueue.sync { [self] in
            self.reconcileDiskIfNeeded()
            guard self.isDirectorySafeNow() else { return (0, 0) }
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: self.directoryURL,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
            ) else {
                return (0, 0)
            }

            var count = 0
            var totalBytes: Int64 = 0
            for file in files where file.pathExtension == "json" {
                let stem = file.deletingPathExtension().lastPathComponent
                guard Self.canonicalValidatedKey(stem) != nil else { continue }
                guard Self.isSafeRegularFile(file) else { continue }
                count += 1
                if let values = try? file.resourceValues(forKeys: [.fileSizeKey]),
                   let size = values.fileSize {
                    totalBytes += Int64(size)
                } else if let attrs = try? fm.attributesOfItem(atPath: file.path),
                          let size = attrs[.size] as? NSNumber {
                    totalBytes += size.int64Value
                }
            }
            return (count, totalBytes)
        }
    }

    // MARK: - Key Encoding & Validation

    private static func normalizedChatEndpoint(for config: TranslationConfig) -> String {
        if let url = LLMClient.chatCompletionsURL(from: config.apiEndpoint, provider: config.provider) {
            return url.absoluteString
        }
        return config.provider.usableEndpoint(config.apiEndpoint)
    }

    private static func updateHasher(_ hasher: inout SHA256, with value: String) {
        let data = Data(value.utf8)
        var lengthLE = UInt64(data.count).littleEndian
        let lengthData = withUnsafeBytes(of: &lengthLE) { Data($0) }
        hasher.update(data: lengthData)
        hasher.update(data: data)
    }

    private static func hexString(from digest: SHA256.Digest) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexAlphabet[Int(byte >> 4)])
            bytes.append(hexAlphabet[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func canonicalValidatedKey(_ key: String) -> String? {
        let utf8 = key.utf8
        guard utf8.count == 64 else { return nil }
        for byte in utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isLower = byte >= 0x61 && byte <= 0x66
            let isUpper = byte >= 0x41 && byte <= 0x46
            guard isDigit || isLower || isUpper else { return nil }
        }
        return key.lowercased()
    }

    // MARK: - Memory LRU (must hold `stateLock`)

    private func insertIntoMemoryLocked(key: String, text: String, expiresAt: Date) {
        if let existing = nodesByKey[key] {
            existing.text = text
            existing.expiresAt = expiresAt
            moveToHead(existing)
            return
        }

        while nodesByKey.count >= maxMemoryEntries {
            guard let lru = removeTail() else { break }
            nodesByKey.removeValue(forKey: lru.key)
            cleanupKeyTrackingIfIdleLocked(for: lru.key)
        }

        let node = LRUNode(key: key, text: text, expiresAt: expiresAt)
        nodesByKey[key] = node
        attachToHead(node)
    }

    private func attachToHead(_ node: LRUNode) {
        node.prev = nil
        node.next = lruHead
        lruHead?.prev = node
        lruHead = node
        if lruTail == nil {
            lruTail = node
        }
    }

    private func detachLRUNode(_ node: LRUNode) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            lruHead = next
        }
        if let next {
            next.prev = prev
        } else {
            lruTail = prev
        }
        node.prev = nil
        node.next = nil
    }

    private func moveToHead(_ node: LRUNode) {
        guard lruHead !== node else { return }
        detachLRUNode(node)
        attachToHead(node)
    }

    private func removeTail() -> LRUNode? {
        guard let tail = lruTail else { return nil }
        detachLRUNode(tail)
        return tail
    }

    private func decrementPendingOpLocked(for key: String) {
        guard let count = pendingKeyOps[key] else { return }
        if count <= 1 {
            pendingKeyOps.removeValue(forKey: key)
            cleanupKeyTrackingIfIdleLocked(for: key)
        } else {
            pendingKeyOps[key] = count - 1
        }
    }

    private func cleanupKeyTrackingIfIdleLocked(for key: String) {
        if pendingKeyOps[key, default: 0] == 0 && nodesByKey[key] == nil {
            keyMutationGeneration.removeValue(forKey: key)
        }
    }

    // MARK: - Disk Operations (must run on `diskQueue`)

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    private func fileURL(for canonicalKey: String) -> URL {
        directoryURL.appendingPathComponent("\(canonicalKey).json", isDirectory: false)
    }

    private static func prepareDirectoryIfSafe(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.path
        guard !path.isEmpty else { return false }
        let fm = FileManager.default

        if let attrs = try? fm.attributesOfItem(atPath: path) {
            return (attrs[.type] as? FileAttributeType) == .typeDirectory
        }

        let parent = url.deletingLastPathComponent()
        if parent.path != "/tmp" && parent.path != "/var",
           let parentAttrs = try? fm.attributesOfItem(atPath: parent.path),
           (parentAttrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return false
        }

        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return false
        }

        guard let createdAttrs = try? fm.attributesOfItem(atPath: path) else {
            return false
        }
        return (createdAttrs[.type] as? FileAttributeType) == .typeDirectory
    }

    private func isDirectorySafeNow() -> Bool {
        guard diskEnabled, maxDiskEntries > 0 else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: directoryURL.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory else {
            return false
        }
        return true
    }

    private static func isSafeRegularFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else {
            return false
        }
        return true
    }

    private func reconcileDiskIfNeeded() {
        guard !didReconcileDisk else { return }
        didReconcileDisk = true
        guard isDirectorySafeNow() else { return }

        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else {
            return
        }

        let now = Date()
        let decoder = Self.makeDecoder()
        var maxSeq: UInt64 = 0
        var fallbackSeq: UInt64 = 0

        for file in files where file.pathExtension == "json" {
            let stem = file.deletingPathExtension().lastPathComponent
            guard let canonicalKey = Self.canonicalValidatedKey(stem) else { continue }
            guard Self.isSafeRegularFile(file) else { continue }

            guard let data = try? Data(contentsOf: file),
                  let record = try? decoder.decode(DiskRecord.self, from: data),
                  !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            if lifetime <= 0 || now.timeIntervalSince(record.cachedAt) >= lifetime {
                try? fm.removeItem(at: file)
                continue
            }

            fallbackSeq &+= 1
            let seq = record.sequence ?? fallbackSeq
            maxSeq = max(maxSeq, seq)
            diskIndex[canonicalKey] = DiskEntryMetadata(cachedAt: record.cachedAt, sequence: seq)
        }

        nextDiskSequence = max(nextDiskSequence, maxSeq)
        trimDiskIfNeeded(now: now)
    }

    private func readDiskRecord(key: String, now: Date) -> DiskReadResult {
        guard isDirectorySafeNow() else { return .miss }
        let url = fileURL(for: key)
        guard Self.isSafeRegularFile(url) else { return .miss }

        do {
            let data = try Data(contentsOf: url)
            let record = try Self.makeDecoder().decode(DiskRecord.self, from: data)
            guard !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .miss
            }
            if lifetime <= 0 || now.timeIntervalSince(record.cachedAt) >= lifetime {
                try? FileManager.default.removeItem(at: url)
                diskIndex.removeValue(forKey: key)
                return .miss
            }
            if diskIndex[key] == nil {
                nextDiskSequence &+= 1
                diskIndex[key] = DiskEntryMetadata(
                    cachedAt: record.cachedAt,
                    sequence: record.sequence ?? nextDiskSequence
                )
            }
            return .hit(text: record.text, expiresAt: record.cachedAt.addingTimeInterval(lifetime))
        } catch {
            return .miss
        }
    }

    private func performDiskWrite(
        key: String,
        text: String,
        cachedAt: Date,
        expectedClearGeneration: UInt64,
        expectedKeyGeneration: UInt64
    ) {
        reconcileDiskIfNeeded()

        stateLock.lock()
        let stillValid = (globalClearGeneration == expectedClearGeneration)
            && (keyMutationGeneration[key] == expectedKeyGeneration)
        if !stillValid {
            if globalClearGeneration == expectedClearGeneration {
                decrementPendingOpLocked(for: key)
            }
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        defer {
            stateLock.lock()
            if globalClearGeneration == expectedClearGeneration {
                decrementPendingOpLocked(for: key)
            }
            stateLock.unlock()
        }

        guard isDirectorySafeNow() else { return }
        let url = fileURL(for: key)

        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           (attrs[.type] as? FileAttributeType) != .typeRegular {
            return
        }

        nextDiskSequence &+= 1
        let seq = nextDiskSequence
        let record = DiskRecord(text: text, cachedAt: cachedAt, sequence: seq)

        do {
            let data = try Self.makeEncoder().encode(record)
            try data.write(to: url, options: .atomic)
            diskIndex[key] = DiskEntryMetadata(cachedAt: cachedAt, sequence: seq)
            trimDiskIfNeeded(now: Date())
        } catch {
            // I/O errors yield misses on future reads without disrupting translation.
        }
    }

    private func performDiskDelete(
        key: String,
        expectedClearGeneration: UInt64,
        expectedKeyGeneration: UInt64
    ) {
        reconcileDiskIfNeeded()

        defer {
            stateLock.lock()
            if globalClearGeneration == expectedClearGeneration {
                decrementPendingOpLocked(for: key)
            }
            stateLock.unlock()
        }

        stateLock.lock()
        let sameClearGen = (globalClearGeneration == expectedClearGeneration)
        let sameKeyGen = (keyMutationGeneration[key] == expectedKeyGeneration)
        stateLock.unlock()

        guard sameClearGen else { return }
        guard isDirectorySafeNow() else { return }

        // Even if a later `set` already incremented `keyMutationGeneration`, its write is
        // queued strictly after this task on `diskQueue`, so deleting here only removes older state.
        _ = sameKeyGen
        let url = fileURL(for: key)
        if Self.isSafeRegularFile(url) {
            try? FileManager.default.removeItem(at: url)
        }
        diskIndex.removeValue(forKey: key)
    }

    private func performDiskClear(expectedClearGeneration: UInt64) {
        didReconcileDisk = true
        diskIndex.removeAll()
        _ = expectedClearGeneration

        guard isDirectorySafeNow() else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else {
            return
        }

        for file in files where file.pathExtension == "json" {
            let stem = file.deletingPathExtension().lastPathComponent
            guard Self.canonicalValidatedKey(stem) != nil else { continue }
            guard Self.isSafeRegularFile(file) else { continue }
            try? fm.removeItem(at: file)
        }
    }

    private func trimDiskIfNeeded(now: Date) {
        guard isDirectorySafeNow() else { return }
        let fm = FileManager.default

        var expiredKeys: [String] = []
        for (key, meta) in diskIndex {
            if lifetime <= 0 || now.timeIntervalSince(meta.cachedAt) >= lifetime {
                expiredKeys.append(key)
            }
        }
        for key in expiredKeys {
            let url = fileURL(for: key)
            if Self.isSafeRegularFile(url) {
                try? fm.removeItem(at: url)
            }
            diskIndex.removeValue(forKey: key)
        }

        guard diskIndex.count > maxDiskEntries else { return }
        let excess = diskIndex.count - maxDiskEntries
        let sorted = diskIndex.sorted { lhs, rhs in
            if lhs.value.cachedAt != rhs.value.cachedAt {
                return lhs.value.cachedAt < rhs.value.cachedAt
            }
            if lhs.value.sequence != rhs.value.sequence {
                return lhs.value.sequence < rhs.value.sequence
            }
            return lhs.key < rhs.key
        }
        for (key, _) in sorted.prefix(excess) {
            let url = fileURL(for: key)
            if Self.isSafeRegularFile(url) {
                try? fm.removeItem(at: url)
            }
            diskIndex.removeValue(forKey: key)
        }
    }
}
