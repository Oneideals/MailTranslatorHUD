import Foundation
import AppKit

public enum MailScriptError: LocalizedError {
    case mailNotRunning
    case noSelection
    case noWindow
    case scriptExecutionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .mailNotRunning:
            return "Apple Mail 未运行，请先打开“邮件”应用"
        case .noSelection:
            return "当前未选中任何邮件，请在“邮件”中选择一封邮件"
        case .noWindow:
            return "未找到“邮件”主窗口"
        case .scriptExecutionFailed(let details):
            return "执行邮件脚本失败: \(details)"
        }
    }
}

public final class MailScriptService {
    public static let shared = MailScriptService()

    private init() {}

    /// 检查 Mail.app 是否正在运行
    public func isMailRunning() -> Bool {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail")
        return apps.contains { !$0.isTerminated }
    }

    /// 只识别阅读 viewer 的窗口，排除撰写窗口与最小化窗口；不读取邮件正文。
    static let readingWindowScript = """
    tell application "Mail"
        repeat with viewer in message viewers
            try
                set readingWindow to window of viewer
                if (visible of readingWindow) and not (miniaturized of readingWindow) then
                    set winBounds to bounds of readingWindow
                    return (item 1 of winBounds as string) & "," & (item 2 of winBounds as string) & "," & (item 3 of winBounds as string) & "," & (item 4 of winBounds as string)
                end if
            end try
        end repeat
        return "ERROR:NO_WINDOW"
    end tell
    """

    public func getMailWindowFrame(primaryScreenHeight: CGFloat? = nil) -> CGRect? {
        guard isMailRunning(), let output = runAppleScript(Self.readingWindowScript) else { return nil }
        return Self.readingWindowFrame(from: output,
            primaryScreenHeight: primaryScreenHeight ?? NSScreen.screens.first?.frame.height ?? 1080)
    }

    static func readingWindowFrame(from output: String, primaryScreenHeight: CGFloat) -> CGRect? {
        let values = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",", omittingEmptySubsequences: false)
        guard values.count == 4 else { return nil }
        let numbers = values.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 4, numbers.allSatisfy(\.isFinite), primaryScreenHeight.isFinite else { return nil }
        let width = numbers[2] - numbers[0], height = numbers[3] - numbers[1]
        let y = Double(primaryScreenHeight) - numbers[3]
        guard width.isFinite, height.isFinite, y.isFinite, width > 80, height > 80 else { return nil }
        return CGRect(x: numbers[0], y: y, width: width, height: height)
    }

    /// 轻量获取当前选中的邮件唯一标识（耗时仅数毫秒，用于侦测用户在 Mail 中是否切换了选中邮件）
    public func getSelectedMailIdentifier() -> String? {
        guard isMailRunning() else { return nil }

        let script = """
        tell application "Mail"
            try
                set sel to selection
                if (count of sel) > 0 then
                    return (id of item 1 of sel) as string
                end if
            end try
            try
                repeat with mv in message viewers
                    set mvSel to selected messages of mv
                    if (count of mvSel) > 0 then
                        return (id of item 1 of mvSel) as string
                    end if
                end repeat
            end try
            return "NONE"
        end tell
        """

        guard let output = runAppleScript(script), output != "NONE", !output.isEmpty, !output.contains("ERROR") else {
            return nil
        }
        return output
    }

    /// 从 Mail.app 提取当前选中的邮件详情（支持多策略冗余容错：顶层 selection + 各 message viewers 的 selected messages）
    public func fetchSelectedMail() throws -> (id: String, subject: String, sender: String, date: String, content: String) {
        guard isMailRunning() else {
            throw MailScriptError.mailNotRunning
        }

        // 使用特殊分隔符包裹，避免邮件文本中本身包含特殊字符冲突
        let delimiter = "====MT_DELIMITER===="
        let script = """
        tell application "Mail"
            set theMsg to missing value
            
            -- 策略 1: 顶层 selection
            try
                set sel to selection
                if (count of sel) > 0 then
                    set theMsg to item 1 of sel
                end if
            end try
            
            -- 策略 2: message viewers 的 selected messages (解决失焦或子视图聚焦时 selection 为空的问题)
            if theMsg is missing value then
                try
                    repeat with mv in message viewers
                        set mvSel to selected messages of mv
                        if (count of mvSel) > 0 then
                            set theMsg to item 1 of mvSel
                            exit repeat
                        end if
                    end repeat
                end try
            end if
            
            if theMsg is missing value then
                return "ERROR:NO_SELECTION"
            end if
            
            set msgId to ""
            try
                set msgId to (id of theMsg) as string
            end try
            
            set msgSubject to ""
            try
                set msgSubject to subject of theMsg
            end try
            
            set msgSender to ""
            try
                set msgSender to sender of theMsg
            end try
            
            set msgDate to ""
            try
                set msgDate to (date received of theMsg) as string
            end try
            
            set msgContent to ""
            try
                set msgContent to content of theMsg
            end try
            
            return msgId & "\(delimiter)" & msgSubject & "\(delimiter)" & msgSender & "\(delimiter)" & msgDate & "\(delimiter)" & msgContent
        end tell
        """

        guard let output = runAppleScript(script) else {
            throw MailScriptError.scriptExecutionFailed("AppleScript 无返回")
        }

        if output.contains("ERROR:NO_SELECTION") {
            throw MailScriptError.noSelection
        }

        let components = output.components(separatedBy: delimiter)
        guard components.count >= 5 else {
            throw MailScriptError.scriptExecutionFailed("解析邮件数据格式失败")
        }

        let rawId = components[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = components[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = components[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let date = components[3].trimmingCharacters(in: .whitespacesAndNewlines)
        // 拼接剩余部分（防止邮件正文内碰巧存在分隔符）
        let content = components[4...].joined(separator: delimiter).trimmingCharacters(in: .newlines)

        let finalId = !rawId.isEmpty ? rawId : "mail_\(abs((subject + sender + date).hashValue))"

        return (
            id: finalId,
            subject: subject.isEmpty ? "(无主题)" : subject,
            sender: sender,
            date: date,
            content: content
        )
    }

    /// 仅用户开启预翻译后调用。只读取当前 viewer 可见列表的后续两封，不改变选择/已读状态。
    /// 不扫描全邮箱；锚点不在前 200 个可见引用中时放弃预翻译。
    public func fetchNearbyMail(after mailId: String, limit: Int = 2) throws -> [EmailMessage] {
        guard isMailRunning(), let numericID = Int(mailId), numericID > 0 else { return [] }
        let limit = min(2, max(0, limit))
        guard limit > 0 else { return [] }
        let field = "MTF-" + UUID().uuidString
        let record = "MTR-" + UUID().uuidString
        let script = """
        with timeout of 5 seconds
            tell application "Mail"
                repeat with mv in message viewers
                    try
                        set chosen to selected messages of mv
                        if (count of chosen) > 0 and (id of item 1 of chosen) is \(numericID) then
                            set shown to visible messages of mv
                            set scanCount to count of shown
                            if scanCount > 200 then set scanCount to 200
                            set anchor to 0
                            repeat with i from 1 to scanCount
                                if (id of item i of shown) is \(numericID) then
                                    set anchor to i
                                    exit repeat
                                end if
                            end repeat
                            if anchor is 0 then return ""
                            set resultText to ""
                            set lastIndex to anchor + \(limit)
                            if lastIndex > (count of shown) then set lastIndex to count of shown
                            if lastIndex > anchor then
                                repeat with j from (anchor + 1) to lastIndex
                                    set msg to item j of shown
                                    set resultText to resultText & ((id of msg) as string) & "\(field)" & (subject of msg) & "\(field)" & (sender of msg) & "\(field)" & ((date received of msg) as string) & "\(field)" & (content of msg) & "\(record)"
                                end repeat
                            end if
                            return resultText
                        end if
                    end try
                end repeat
                return ""
            end tell
        end timeout
        """
        guard let output = runAppleScript(script) else { return [] }
        return output.components(separatedBy: record).prefix(limit).compactMap { raw in
            let parts = raw.components(separatedBy: field)
            guard parts.count >= 5, !parts[0].isEmpty else { return nil }
            return EmailMessage(id: parts[0], subject: parts[1], sender: parts[2], date: parts[3],
                                rawContent: parts[4...].joined(separator: field))
        }
    }

    /// 在 Mail.app 中针对当前选中的邮件打开回复窗口并填入草稿
    public func createReplyInMail(replyBody: String, expectedMailId: String? = nil) -> Bool {
        guard let script = Self.replyScript(replyBody: replyBody, expectedMailId: expectedMailId),
              let output = runAppleScript(script) else { return false }
        return output == "OK"
    }

    static func replyScript(replyBody: String, expectedMailId: String?) -> String? {
        let selectionGuard: String
        if let expectedMailId {
            guard let numericID = Int(expectedMailId), numericID > 0 else { return nil }
            selectionGuard = "if ((id of theMsg) as string) is not \"\(numericID)\" then return \"ERROR:SELECTION_CHANGED\""
        } else { selectionGuard = "" }
        // 对文本进行 AppleScript 安全转义
        let escapedBody = replyBody
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")

        let script = """
        tell application "Mail"
            set theMsg to missing value
            try
                set sel to selection
                if (count of sel) > 0 then
                    set theMsg to item 1 of sel
                end if
            end try
            if theMsg is missing value then
                try
                    repeat with mv in message viewers
                        set mvSel to selected messages of mv
                        if (count of mvSel) > 0 then
                            set theMsg to item 1 of mvSel
                            exit repeat
                        end if
                    end repeat
                end try
            end if
            
            if theMsg is not missing value then
                \(selectionGuard)
                set replyMsg to reply theMsg with opening window
                set content of replyMsg to "\(escapedBody)" & return & return & (content of replyMsg)
                activate
                return "OK"
            else
                return "ERROR:NO_SELECTION"
            end if
        end tell
        """

        return script
    }

    // MARK: - 内部 AppleScript 执行封装
    private static let appleScriptGate = AppleScriptGate()

    private func runAppleScript(_ source: String) -> String? {
        // AppleScript 运行时不是线程安全的：200ms 轮询与后台选中检测并发调用会
        // EXC_BAD_ACCESS 崩在 AppleScriptUnlocker。这里串行化快路径。
        // 不能用独立 osascript 进程替代：TCC 授权是父 App 维度的，子进程会被挡住。
        // 也不能用普通 NSLock：executeAndReturnError 会泵主线程 run loop，
        // 同线程重入时会等自己手里的锁，把整个主线程冻住（HUD 再也弹不出来）。
        let inProcessResult: String? = Self.appleScriptGate.run {
            var errorDict: NSDictionary?
            guard let appleScript = NSAppleScript(source: source) else { return nil }
            let eventResult = appleScript.executeAndReturnError(&errorDict)
            guard errorDict == nil, let stringValue = eventResult.stringValue else { return nil }
            return stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let inProcessResult { return inProcessResult }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]

        let pipe = Pipe()
        let errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors
        // Drain both pipes while the process runs. Waiting first deadlocks on large mail bodies.
        errors.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        defer { errors.fileHandleForReading.readabilityHandler = nil }

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let output = String(data: data, encoding: .utf8)
            return output?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }
}
