import Foundation

/// 打字机回放的节奏计划：把「逐字回调、10ms/字」改写成「按块回调、10ms/块」。
///
/// 原实现逐 `Character` 回调，一段 3000 字的正文要打 30 秒，整封多段邮件甚至要几分钟——
/// 用户读完这段的时间远短于此，等待就变成了纯粹的拖沓。
/// 这里把「单段最多 `maxChunkCount` 个 chunk」定成不变量：段落越长，单块携带的字数越多，
/// 单段回放时长封在 1.5 秒（150 × 10ms）以内，而短段落仍然是逐字涌现的观感。
public struct TypewriterPlan: Sendable, Equatable {

    /// 单段最多切多少个 chunk：150 个 chunk × 10ms = 1.5 秒上限
    public static let maxChunkCount = 150

    /// 相邻两个 chunk 之间的回放间隔（10ms）
    public static let delayNanos: UInt64 = 10_000_000

    /// 每次回调携带的字符数。`characterCount <= maxChunkCount` 时为 1（保持逐字涌现）
    public let chunkSize: Int

    /// 相邻两个 chunk 之间的间隔（纳秒）
    public let delayNanos: UInt64

    /// 整段回放预计耗时（纳秒）。空段落为 0，否则 `chunkCount * delayNanos`
    public var estimatedDurationNanos: UInt64

    /// 只允许经由 `make(characterCount:)` 构造：`chunkSize` / 时长三个字段互相约束，
    /// 手工拼装很容易造出「chunkSize = 0」（切块死循环）或时长为负的组合。
    private init(chunkSize: Int, delayNanos: UInt64, estimatedDurationNanos: UInt64) {
        self.chunkSize = chunkSize
        self.delayNanos = delayNanos
        self.estimatedDurationNanos = estimatedDurationNanos
    }

    /// 按段落字数算出回放计划。
    ///
    /// - Parameter characterCount: 段落字符数（`Character` 个数）。负数按 0 处理：
    ///   时长是 `UInt64`，负数直接进 `Double` 取整会溢出崩溃。
    /// - Returns: `chunkSize = max(1, ceil(字数 / 150))`，时长 = `ceil(字数 / chunkSize) * 10ms`。
    public static func make(characterCount: Int) -> TypewriterPlan {
        let safeCount = max(0, characterCount)
        let chunkSize = max(1, Int(ceil(Double(safeCount) / Double(maxChunkCount))))
        let chunkCount = safeCount == 0 ? 0 : Int(ceil(Double(safeCount) / Double(chunkSize)))

        return TypewriterPlan(
            chunkSize: chunkSize,
            delayNanos: Self.delayNanos,
            estimatedDurationNanos: UInt64(chunkCount) * Self.delayNanos
        )
    }

    /// 把正文按 `chunkSize` 切成回放块。
    ///
    /// 按 `Character` 切而不是按 UTF-8 / UTF-16 偏移切：emoji、组合字符等字形簇不会被切坏。
    /// 尾部不足一块时整块输出，绝不丢字；空文本返回空数组（没有可回调的内容）。
    public func chunks(of text: String) -> [String] {
        guard !text.isEmpty else { return [] }

        var result: [String] = []
        result.reserveCapacity((text.count + chunkSize - 1) / chunkSize)

        // 用 `[Character]` 缓冲而非 `String` 拼接：`Array.count` 是 O(1)，
        // 免掉 `String.count` 每追加一个字都要扫一遍字形簇的 O(n²) 开销。
        var buffer: [Character] = []
        buffer.reserveCapacity(chunkSize)

        for character in text {
            buffer.append(character)
            if buffer.count == chunkSize {
                result.append(String(buffer))
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            result.append(String(buffer))
        }
        return result
    }
}
