import Foundation
import XCTest
import MailTranslatorHUD

final class ParagraphTranslationCacheTests: XCTestCase {

    // MARK: - Helpers

    private final class ThreadSafeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var failures: [String] = []

        func recordFailure(_ message: String) {
            lock.lock()
            defer { lock.unlock() }
            failures.append(message)
        }

        var allFailures: [String] {
            lock.lock()
            defer { lock.unlock() }
            return failures
        }
    }

    private func makeTempDirectory(name: String = #function) throws -> URL {
        let sanitized = name
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: ":", with: "_")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ParagraphTranslationCacheTests-\(sanitized)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeConfig(
        provider: TranslationProvider = .deepseek,
        apiEndpoint: String = "https://api.deepseek.com/v1",
        apiKey: String = "synthetic-secret-key",
        modelName: String = "deepseek-chat",
        agyPath: String = "",
        llmFallback: LLMFallbackProfile? = nil,
        maxConcurrentRequests: Int = 2
    ) -> TranslationConfig {
        TranslationConfig(
            provider: provider,
            apiEndpoint: apiEndpoint,
            apiKey: apiKey,
            modelName: modelName,
            agyPath: agyPath,
            llmFallback: llmFallback,
            maxConcurrentRequests: maxConcurrentRequests
        )
    }

    private func makeKey(
        original: String = "Synthetic paragraph one for testing.",
        context: String = "Subject: Quarterly Planning\nSynthetic surrounding context.",
        targetLang: TargetLanguage = .zhHans,
        config: TranslationConfig? = nil
    ) -> String {
        ParagraphTranslationCache.makeKey(
            original: original,
            context: context,
            targetLang: targetLang,
            config: config ?? makeConfig()
        )
    }

    private func writeFixture(
        to directory: URL,
        key: String,
        text: String,
        cachedAt: Date,
        sequence: UInt64? = nil
    ) throws {
        var payload: [String: Any] = [
            "text": text,
            "cachedAt": cachedAt.timeIntervalSince1970
        ]
        if let sequence {
            payload["sequence"] = sequence
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let fileURL = directory.appendingPathComponent("\(key).json", isDirectory: false)
        try data.write(to: fileURL, options: .atomic)
    }

    private func isLowercaseHex64(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == 64 else { return false }
        return utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    // MARK: - 1. API & Directory Contract

    func testCacheDirectoryAndSharedInstance() {
        let expected = MailCacheService.cacheDirectory.appendingPathComponent("Paragraphs", isDirectory: true)
        XCTAssertEqual(ParagraphTranslationCache.cacheDirectory, expected)
        XCTAssertTrue(ParagraphTranslationCache.shared === ParagraphTranslationCache.shared)
    }

    // MARK: - 2. Key Generation Dimensions, Normalization, Collision Safety & Secret Independence

    func testMakeKeyProduces64HexASCIIAndVariesAcrossAllDimensions() {
        let baseConfig = makeConfig()
        let baseKey = makeKey(config: baseConfig)
        XCTAssertTrue(isLowercaseHex64(baseKey), "Key must be 64 lowercase hex ASCII characters: \(baseKey)")
        XCTAssertEqual(baseKey, makeKey(config: baseConfig), "makeKey must be deterministic")

        let changedOriginal = makeKey(original: "Synthetic paragraph two for testing.", config: baseConfig)
        let changedContext = makeKey(context: "Subject: Different Context\nSynthetic surrounding context.", config: baseConfig)
        let changedTargetLang = makeKey(targetLang: .en, config: baseConfig)
        let changedEndpoint = makeKey(config: makeConfig(apiEndpoint: "https://relay.invalid/v1"))
        let changedProvider = makeKey(config: makeConfig(provider: .custom))
        let changedModel = makeKey(config: makeConfig(modelName: "deepseek-reasoner"))

        // Also ensure trailing context changes matter (complete context, not truncated prefix)
        let prefixSameContextA = makeKey(context: String(repeating: "ctx-", count: 200) + "tail-A", config: baseConfig)
        let prefixSameContextB = makeKey(context: String(repeating: "ctx-", count: 200) + "tail-B", config: baseConfig)

        let allKeys = [
            baseKey,
            changedOriginal,
            changedContext,
            changedTargetLang,
            changedEndpoint,
            changedProvider,
            changedModel
        ]
        XCTAssertEqual(Set(allKeys).count, allKeys.count, "Every key dimension must produce a distinct SHA256 digest")
        XCTAssertNotEqual(prefixSameContextA, prefixSameContextB, "Complete context must contribute to key")

        // Verify non-HTTP providers and Apple/AGy/Mock providers also produce distinct keys when provider differs
        let mockKey = makeKey(config: makeConfig(provider: .mock, apiEndpoint: "", apiKey: "", modelName: "shared-model"))
        let appleKey = makeKey(config: makeConfig(provider: .appleSystem, apiEndpoint: "", apiKey: "", modelName: "shared-model"))
        let agyKey = makeKey(config: makeConfig(provider: .agyCLI, apiEndpoint: "", apiKey: "", modelName: "shared-model"))
        XCTAssertEqual(Set([mockKey, appleKey, agyKey]).count, 3)
    }

    func testMakeKeyIsCollisionSafeAcrossFieldBoundaries() {
        let base = makeConfig()
        let keyA = makeKey(original: "alpha\u{1f}beta", context: "gamma", config: base)
        let keyB = makeKey(original: "alpha", context: "beta\u{1f}gamma", config: base)
        XCTAssertNotEqual(keyA, keyB, "Unit-separator bytes inside content must not cause boundary collisions")

        let keyC = makeKey(original: "ab", context: "c", config: base)
        let keyD = makeKey(original: "a", context: "bc", config: base)
        XCTAssertNotEqual(keyC, keyD)
    }

    func testMakeKeyNormalizesChatEndpointsEquivalently() {
        let deepseekVariants = [
            "",
            "   \n\t ",
            "https://api.deepseek.com/v1",
            "https://api.deepseek.com/v1/",
            "https://api.deepseek.com/v1///",
            "https://api.deepseek.com/v1/chat/completions",
            "https://api.deepseek.com/v1/chat/completions/",
            "  https://api.deepseek.com/v1/chat/completions///  "
        ]
        let deepseekKeys = deepseekVariants.map {
            makeKey(config: makeConfig(provider: .deepseek, apiEndpoint: $0))
        }
        XCTAssertEqual(Set(deepseekKeys).count, 1, "Equivalent DeepSeek chat endpoints must share the same cache key")

        let openaiVariants = [
            "",
            "https://api.openai.com/v1",
            "https://api.openai.com/v1/",
            "https://api.openai.com/v1/chat/completions",
            "https://api.openai.com/v1/chat/completions/"
        ]
        let openaiKeys = openaiVariants.map {
            makeKey(config: makeConfig(provider: .openai, apiEndpoint: $0, modelName: "gpt-4o-mini"))
        }
        XCTAssertEqual(Set(openaiKeys).count, 1, "Equivalent OpenAI chat endpoints must share the same cache key")

        let customVariants = [
            "https://proxy.invalid/api/v1",
            "https://proxy.invalid/api/v1/",
            "https://proxy.invalid/api/v1/chat/completions",
            "  https://proxy.invalid/api/v1/chat/completions/  "
        ]
        let customKeys = customVariants.map {
            makeKey(config: makeConfig(provider: .custom, apiEndpoint: $0, modelName: "custom-model"))
        }
        XCTAssertEqual(Set(customKeys).count, 1, "Equivalent custom chat endpoints must share the same cache key")

        let distinctCustomKey = makeKey(config: makeConfig(provider: .custom, apiEndpoint: "https://other-proxy.invalid/api/v1", modelName: "custom-model"))
        XCTAssertNotEqual(customKeys[0], distinctCustomKey)

        let mockEmpty = makeKey(config: makeConfig(provider: .mock, apiEndpoint: "", apiKey: "", modelName: "mock-engine"))
        let mockWhitespace = makeKey(config: makeConfig(provider: .mock, apiEndpoint: "   ", apiKey: "", modelName: "mock-engine"))
        XCTAssertEqual(mockEmpty, mockWhitespace)
    }

    func testMakeKeyIsIndependentOfAPIKeySecretsAndRuntimeOptions() {
        let keyNoSecret = makeKey(config: makeConfig(apiKey: ""))
        let keySecretA = makeKey(config: makeConfig(apiKey: "sk-synthetic-alpha-12345"))
        let keySecretB = makeKey(config: makeConfig(
            apiKey: "sk-synthetic-beta-99999",
            agyPath: "/usr/local/bin/agy",
            llmFallback: LLMFallbackProfile(provider: .openai, endpoint: "https://api.openai.com/v1", model: "gpt-4o-mini"),
            maxConcurrentRequests: 4
        ))

        XCTAssertEqual(keyNoSecret, keySecretA)
        XCTAssertEqual(keyNoSecret, keySecretB)
    }

    // MARK: - 3. Validation, Empty Text, Malformed Keys & Path Safety

    func testEmptyAndWhitespaceOnlyTranslationTextIsNotCached() throws {
        let dir = try makeTempDirectory()
        let cache = ParagraphTranslationCache(directory: dir)
        let key = makeKey()

        cache.set(key: key, text: "")
        cache.set(key: key, text: "   ")
        cache.set(key: key, text: "\n\t\r ")

        XCTAssertNil(cache.get(key: key))
        XCTAssertEqual(cache.diskUsage().count, 0)
        XCTAssertEqual(cache.diskUsage().totalBytes, 0)

        // Persisted fixture containing whitespace-only text must also yield a cache miss
        try writeFixture(to: dir, key: key, text: " \n\t ", cachedAt: Date())
        XCTAssertNil(cache.get(key: key))
    }

    func testMalformedAndTraversalKeysAreRejectedBeforeMemoryOrDiskAccess() throws {
        let dir = try makeTempDirectory()
        let cache = ParagraphTranslationCache(directory: dir)
        let validKey = makeKey()
        let fullwidthZero = String(repeating: "\u{FF10}", count: 64)

        let malformedKeys = [
            "",
            String(validKey.dropLast()),                       // 63 chars
            validKey + "a",                                    // 65 chars
            String(repeating: "g", count: 64),                 // non-hex ASCII
            fullwidthZero,                                     // non-ASCII digit
            "../" + String(validKey.dropFirst(3)),             // relative traversal
            "../../etc/passwd",
            "/tmp/arbitrary",
            "abcd/efgh" + String(repeating: "0", count: 55),
            validKey + ".json",
            " " + validKey,
            validKey + "\n",
            String(validKey.dropLast()) + "\0"
        ]

        for badKey in malformedKeys {
            cache.set(key: badKey, text: "Should never be cached")
            XCTAssertNil(cache.get(key: badKey), "Malformed key must return nil: \(badKey.debugDescription)")
            cache.remove(key: badKey)
        }

        XCTAssertEqual(cache.diskUsage().count, 0)
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(contents.isEmpty, "No files should be created for malformed keys")

        // Valid uppercase 64-hex ASCII characters should work consistently
        let upperKey = validKey.uppercased()
        cache.set(key: upperKey, text: "Synthetic translation")
        XCTAssertEqual(cache.get(key: validKey), "Synthetic translation")
        XCTAssertEqual(cache.get(key: upperKey), "Synthetic translation")
        XCTAssertEqual(cache.diskUsage().count, 1)
    }

    // MARK: - 4. Memory LRU & Disk Persistence Across Restart

    func testMemoryAndDiskPersistenceAcrossInstanceRestart() throws {
        let dir = try makeTempDirectory()
        let key = makeKey(original: "Synthetic greeting.", context: "Ctx-1")
        let translated = "合成问候译文。"

        let cache1 = ParagraphTranslationCache(directory: dir)
        cache1.set(key: key, text: translated)
        XCTAssertEqual(cache1.get(key: key), translated)

        let usage = cache1.diskUsage() // Flushes pending async writes deterministically
        XCTAssertEqual(usage.count, 1)
        XCTAssertGreaterThan(usage.totalBytes, 0)

        let cache2 = ParagraphTranslationCache(directory: dir)
        XCTAssertEqual(cache2.get(key: key), translated)

        // Confirm memory cache serves hits even after disk file is deleted
        let fileURL = dir.appendingPathComponent("\(key).json", isDirectory: false)
        try FileManager.default.removeItem(at: fileURL)
        XCTAssertEqual(cache2.get(key: key), translated, "Second read should hit L1 memory cache")

        // A third fresh instance without the disk file should miss
        let cache3 = ParagraphTranslationCache(directory: dir)
        XCTAssertNil(cache3.get(key: key))
    }

    func testMemoryLRUEvictionPreservesRecentlyAccessedAndFallsBackToDisk() throws {
        // Part A: Disk disabled (maxDiskEntries = 0) to observe L1 memory LRU eviction order directly
        let memOnlyDir = try makeTempDirectory(name: "memOnly")
        let memCache = ParagraphTranslationCache(directory: memOnlyDir, maxMemoryEntries: 2, maxDiskEntries: 0)

        let k1 = makeKey(original: "P1")
        let k2 = makeKey(original: "P2")
        let k3 = makeKey(original: "P3")

        memCache.set(key: k1, text: "T1")
        memCache.set(key: k2, text: "T2")
        XCTAssertEqual(memCache.get(key: k1), "T1", "Accessing k1 promotes it to MRU")
        memCache.set(key: k3, text: "T3") // Must evict k2 (LRU), keeping k1 and k3

        XCTAssertNil(memCache.get(key: k2), "LRU entry k2 must be evicted from memory")
        XCTAssertEqual(memCache.get(key: k1), "T1")
        XCTAssertEqual(memCache.get(key: k3), "T3")
        XCTAssertEqual(memCache.diskUsage().count, 0)

        // Part B: With disk enabled, memory-evicted entry k2 falls back to disk
        let hybridDir = try makeTempDirectory(name: "hybrid")
        let hybridCache = ParagraphTranslationCache(directory: hybridDir, maxMemoryEntries: 2, maxDiskEntries: 10)
        hybridCache.set(key: k1, text: "T1")
        hybridCache.set(key: k2, text: "T2")
        _ = hybridCache.get(key: k1)
        hybridCache.set(key: k3, text: "T3")

        XCTAssertEqual(hybridCache.diskUsage().count, 3)
        XCTAssertEqual(hybridCache.get(key: k2), "T2", "Memory-evicted entry must still be served from disk")
        XCTAssertEqual(hybridCache.get(key: k1), "T1")
        XCTAssertEqual(hybridCache.get(key: k3), "T3")
    }

    // MARK: - 5. Disk Capacity Trimming & Expiry

    func testDiskCapacityTrimmingOnWritesAndAcrossRestart() throws {
        let dir = try makeTempDirectory()
        let keys = (1...5).map { makeKey(original: "Paragraph-\($0)") }

        let cache1 = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 2, maxDiskEntries: 3)
        for (idx, key) in keys.enumerated() {
            cache1.set(key: key, text: "Translation-\(idx + 1)")
        }

        let usage1 = cache1.diskUsage()
        XCTAssertEqual(usage1.count, 3, "Disk capacity must trim persisted entries to maxDiskEntries")

        // Restart with memory empty to verify oldest persisted entries were trimmed
        let cache2 = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 10, maxDiskEntries: 3)
        XCTAssertNil(cache2.get(key: keys[0]))
        XCTAssertNil(cache2.get(key: keys[1]))
        XCTAssertEqual(cache2.get(key: keys[2]), "Translation-3")
        XCTAssertEqual(cache2.get(key: keys[3]), "Translation-4")
        XCTAssertEqual(cache2.get(key: keys[4]), "Translation-5")

        // Restart with tighter maxDiskEntries trims existing persisted entries down to new cap
        let cache3 = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 10, maxDiskEntries: 1)
        XCTAssertEqual(cache3.diskUsage().count, 1)
        XCTAssertNil(cache3.get(key: keys[2]))
        XCTAssertNil(cache3.get(key: keys[3]))
        XCTAssertEqual(cache3.get(key: keys[4]), "Translation-5")
    }

    func testPersistedFixtureExpiryDefaultAndCustomLifetime() throws {
        let dir = try makeTempDirectory()
        let now = Date()

        let expiredDefaultKey = makeKey(original: "Expired-31d")
        let validDefaultKey = makeKey(original: "Valid-29d")
        try writeFixture(
            to: dir,
            key: expiredDefaultKey,
            text: "Stale 31-day translation",
            cachedAt: now.addingTimeInterval(-31 * 86400),
            sequence: 1
        )
        try writeFixture(
            to: dir,
            key: validDefaultKey,
            text: "Valid 29-day translation",
            cachedAt: now.addingTimeInterval(-29 * 86400),
            sequence: 2
        )

        let defaultCache = ParagraphTranslationCache(directory: dir)
        XCTAssertEqual(defaultCache.diskUsage().count, 1, "Startup reconciliation should purge expired 31-day entry")
        XCTAssertNil(defaultCache.get(key: expiredDefaultKey))
        XCTAssertEqual(defaultCache.get(key: validDefaultKey), "Valid 29-day translation")

        // Custom shorter lifetime (60s) rejects a 2-minute-old fixture while keeping a 10-second-old one
        let customDir = try makeTempDirectory(name: "customLifetime")
        let staleShortKey = makeKey(original: "Stale-120s")
        let freshShortKey = makeKey(original: "Fresh-10s")
        try writeFixture(
            to: customDir,
            key: staleShortKey,
            text: "Stale short TTL translation",
            cachedAt: now.addingTimeInterval(-120),
            sequence: 1
        )
        try writeFixture(
            to: customDir,
            key: freshShortKey,
            text: "Fresh short TTL translation",
            cachedAt: now.addingTimeInterval(-10),
            sequence: 2
        )

        let shortCache = ParagraphTranslationCache(directory: customDir, lifetime: 60)
        XCTAssertNil(shortCache.get(key: staleShortKey))
        XCTAssertEqual(shortCache.get(key: freshShortKey), "Fresh short TTL translation")
        XCTAssertEqual(shortCache.diskUsage().count, 1)
    }

    func testZeroAndNonpositiveBoundsHandling() throws {
        let key = makeKey(original: "Zero-bounds")

        let zeroMemDir = try makeTempDirectory(name: "zeroMem")
        let zeroMemCache = ParagraphTranslationCache(directory: zeroMemDir, maxMemoryEntries: 0, maxDiskEntries: 2)
        zeroMemCache.set(key: key, text: "Persisted without memory")
        XCTAssertEqual(zeroMemCache.get(key: key), "Persisted without memory")
        XCTAssertEqual(zeroMemCache.diskUsage().count, 1)

        let negativeCapsDir = try makeTempDirectory(name: "negativeCaps")
        let negativeCapsCache = ParagraphTranslationCache(directory: negativeCapsDir, maxMemoryEntries: -5, maxDiskEntries: -10)
        negativeCapsCache.set(key: key, text: "Disabled everywhere")
        XCTAssertNil(negativeCapsCache.get(key: key))
        XCTAssertEqual(negativeCapsCache.diskUsage().count, 0)
        negativeCapsCache.remove(key: key)
        negativeCapsCache.clear()

        let zeroLifetimeDir = try makeTempDirectory(name: "zeroLifetime")
        let zeroLifetimeCache = ParagraphTranslationCache(directory: zeroLifetimeDir, maxMemoryEntries: 10, maxDiskEntries: 10, lifetime: 0)
        zeroLifetimeCache.set(key: key, text: "Immediately expired")
        XCTAssertNil(zeroLifetimeCache.get(key: key))
        XCTAssertEqual(zeroLifetimeCache.diskUsage().count, 0)

        let negativeLifetimeDir = try makeTempDirectory(name: "negativeLifetime")
        let negativeLifetimeCache = ParagraphTranslationCache(directory: negativeLifetimeDir, lifetime: -30)
        negativeLifetimeCache.set(key: key, text: "Immediately expired negative")
        XCTAssertNil(negativeLifetimeCache.get(key: key))
        XCTAssertEqual(negativeLifetimeCache.diskUsage().count, 0)
    }

    // MARK: - 6. Disk Corruption & Unsafe Symlink Protection

    func testCorruptedDiskFileYieldsCacheMissWithoutBreakingSubsequentWrites() throws {
        let dir = try makeTempDirectory()
        let key = makeKey(original: "Corrupt-test")
        let fileURL = dir.appendingPathComponent("\(key).json", isDirectory: false)
        try Data("{not valid json".utf8).write(to: fileURL, options: .atomic)

        let cache = ParagraphTranslationCache(directory: dir)
        XCTAssertNil(cache.get(key: key), "Corrupted JSON must return nil instead of throwing")

        cache.set(key: key, text: "Recovered synthetic text")
        XCTAssertEqual(cache.get(key: key), "Recovered synthetic text")
        XCTAssertEqual(cache.diskUsage().count, 1)
    }

    func testSymlinkedEntryAndSymlinkedDirectoryAreRejectedSafely() throws {
        // Symlinked entry inside valid cache directory
        let dir = try makeTempDirectory(name: "symlinkEntryDir")
        let externalFile = try makeTempDirectory(name: "externalTarget")
            .appendingPathComponent("secret.json", isDirectory: false)
        let key = makeKey(original: "Symlink-entry")
        try JSONSerialization.data(withJSONObject: [
            "text": "Should not be read via symlink",
            "cachedAt": Date().timeIntervalSince1970
        ]).write(to: externalFile, options: .atomic)

        let symlinkEntry = dir.appendingPathComponent("\(key).json", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: externalFile)

        let cache = ParagraphTranslationCache(directory: dir)
        XCTAssertNil(cache.get(key: key), "Cache must refuse to read symlinked entry files")
        XCTAssertEqual(cache.diskUsage().count, 0)

        // Symlinked cache directory itself
        let realTargetDir = try makeTempDirectory(name: "realTargetDir")
        let linkParent = try makeTempDirectory(name: "linkParent")
        let symlinkDir = linkParent.appendingPathComponent("ParagraphsLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realTargetDir)

        let symlinkCache = ParagraphTranslationCache(directory: symlinkDir)
        symlinkCache.set(key: key, text: "Must not persist into symlink target")
        XCTAssertEqual(symlinkCache.diskUsage().count, 0)
        let targetContents = try FileManager.default.contentsOfDirectory(atPath: realTargetDir.path)
        XCTAssertTrue(targetContents.isEmpty, "Symlinked cache directory must not be written into")
    }

    // MARK: - 7. Remove/Clear Synchronization & Anti-Resurrection

    func testRemoveWaitsForQueuedWritesAndPreventsResurrection() throws {
        let dir = try makeTempDirectory()
        let targetKey = makeKey(original: "Target-to-remove")
        let survivorKey = makeKey(original: "Survivor-entry")

        let cache = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 50, maxDiskEntries: 100)
        for iteration in 0..<40 {
            cache.set(key: targetKey, text: "Queued-value-\(iteration)")
        }
        cache.set(key: survivorKey, text: "Keep-me")

        // Synchronously waits for earlier queued writes and deletes targetKey
        cache.remove(key: targetKey)

        XCTAssertNil(cache.get(key: targetKey))
        XCTAssertEqual(cache.get(key: survivorKey), "Keep-me")
        XCTAssertEqual(cache.diskUsage().count, 1)

        let restarted = ParagraphTranslationCache(directory: dir)
        XCTAssertNil(restarted.get(key: targetKey), "Stale queued writes must not resurrect removed key")
        XCTAssertEqual(restarted.get(key: survivorKey), "Keep-me")
    }

    func testClearWaitsForQueuedWritesAndPreventsResurrection() throws {
        let dir = try makeTempDirectory()
        let keys = (0..<50).map { makeKey(original: "Queued-\($0)") }

        let cache = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 100, maxDiskEntries: 200)
        for (idx, key) in keys.enumerated() {
            cache.set(key: key, text: "Synthetic-\(idx)")
        }

        // Immediately clear while async writes are queued
        cache.clear()

        XCTAssertEqual(cache.diskUsage().count, 0)
        for key in keys {
            XCTAssertNil(cache.get(key: key))
        }

        // Verify no queued write resurrects on disk after restart
        let restarted = ParagraphTranslationCache(directory: dir)
        XCTAssertEqual(restarted.diskUsage().count, 0)
        for key in keys {
            XCTAssertNil(restarted.get(key: key))
        }

        // Subsequent writes after clear continue working normally
        let postClearKey = keys[0]
        cache.set(key: postClearKey, text: "Post-clear translation")
        XCTAssertEqual(cache.get(key: postClearKey), "Post-clear translation")
        XCTAssertEqual(cache.diskUsage().count, 1)
    }

    // MARK: - 8. Concurrency & Anti-Repopulation Safety

    func testConcurrentGetSetRemoveClearSafety() throws {
        let dir = try makeTempDirectory()
        let cache = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 16, maxDiskEntries: 32)
        let keys = (0..<24).map { makeKey(original: "Concurrent-\($0)") }
        let expectedValuesByKey: [String: Set<String>] = Dictionary(uniqueKeysWithValues: keys.enumerated().map { idx, key in
            (key, ["Val-\(idx)-A", "Val-\(idx)-B", "Val-\(idx)-C"])
        })
        let recorder = ThreadSafeRecorder()

        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for step in 0..<150 {
                let keyIndex = (worker * 17 + step) % keys.count
                let key = keys[keyIndex]

                switch (worker + step) % 6 {
                case 0, 1:
                    let variant = ["A", "B", "C"][step % 3]
                    cache.set(key: key, text: "Val-\(keyIndex)-\(variant)")
                case 2, 3:
                    if let got = cache.get(key: key) {
                        let allowed = expectedValuesByKey[key] ?? []
                        if !allowed.contains(got) {
                            recorder.recordFailure("Unexpected value '\(got)' for key index \(keyIndex)")
                        }
                    }
                case 4:
                    if step % 12 == 0 {
                        cache.clear()
                    } else {
                        cache.remove(key: key)
                    }
                default:
                    let usage = cache.diskUsage()
                    if usage.count < 0 || usage.totalBytes < 0 || usage.count > 32 {
                        recorder.recordFailure("Invalid disk usage observed: \(usage)")
                    }
                }
            }
        }

        XCTAssertEqual(recorder.allFailures, [])

        cache.clear()
        XCTAssertEqual(cache.diskUsage().count, 0)
        for key in keys {
            XCTAssertNil(cache.get(key: key))
        }
    }

    func testConcurrentGetFromDiskDoesNotRepopulateClearedOrRemovedEntries() throws {
        let dir = try makeTempDirectory()
        let keys = (0..<12).map { makeKey(original: "Race-\($0)") }

        for round in 0..<15 {
            // Seed disk via first instance, flush, then race cold-memory reads against clear/remove
            let seeder = ParagraphTranslationCache(directory: dir)
            for (idx, key) in keys.enumerated() {
                seeder.set(key: key, text: "Round-\(round)-Text-\(idx)")
            }
            XCTAssertEqual(seeder.diskUsage().count, keys.count)

            let cache = ParagraphTranslationCache(directory: dir, maxMemoryEntries: 32, maxDiskEntries: 32)
            let startGroup = DispatchGroup()
            startGroup.enter()

            let workersGroup = DispatchGroup()
            for idx in 0..<keys.count {
                workersGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    startGroup.wait()
                    _ = cache.get(key: keys[idx])
                    workersGroup.leave()
                }
            }

            workersGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                startGroup.wait()
                if round.isMultiple(of: 2) {
                    cache.clear()
                } else {
                    for key in keys {
                        cache.remove(key: key)
                    }
                }
                workersGroup.leave()
            }

            startGroup.leave()
            workersGroup.wait()

            XCTAssertEqual(cache.diskUsage().count, 0, "Round \(round): disk must stay empty after concurrent clear/remove")
            for key in keys {
                XCTAssertNil(cache.get(key: key), "Round \(round): concurrent get must not repopulate cleared/removed entry")
            }
        }
    }
}
