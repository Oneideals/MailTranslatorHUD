import Foundation

/// AppleScript 串行闸。
///
/// `NSAppleScript.executeAndReturnError` 在执行期间会泵主线程 run loop，
/// 于是 200ms 轮询里的另一个 AppleScript 调用可能**在同一线程重入**。
/// 用普通 `NSLock` 会自锁死（主线程等自己手里的锁）；让重入真的并发执行
/// 又会撞回 `EXC_BAD_ACCESS`。这里两者都挡住：
///
/// - 跨线程并发：由递归锁排队，串行执行；
/// - 同线程重入：直接返回 `nil`，把这次机会让给外层那次 AppleScript，
///   下一轮轮询再取。
public final class AppleScriptGate {
    private let lock = NSRecursiveLock()
    private let executingKey = "com.vibecoding.MailTranslatorHUD.AppleScriptGate.executing"

    public init() {}

    /// 串行执行 `body`；若当前线程已在本闸内（重入），返回 `nil` 且不执行 `body`。
    public func run<T>(_ body: () -> T?) -> T? {
        if Thread.current.threadDictionary[executingKey] != nil {
            return nil
        }

        lock.lock()
        Thread.current.threadDictionary[executingKey] = true
        defer {
            Thread.current.threadDictionary[executingKey] = nil
            lock.unlock()
        }
        return body()
    }
}
