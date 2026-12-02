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

    /// 获取 Mail.app 当前真实可见窗口的 Bounds (基于 macOS 屏幕坐标系: 左下角为原点)
    public func getMailWindowFrame() -> CGRect? {
        guard isMailRunning() else { return nil }

        let script = """
        tell application "Mail"
            set visWins to (windows whose visible is true)
            if (count of visWins) > 0 then
                set winBounds to bounds of (item 1 of visWins)
                return (item 1 of winBounds as string) & "," & (item 2 of winBounds as string) & "," & (item 3 of winBounds as string) & "," & (item 4 of winBounds as string)
            else
                return "ERROR:NO_WINDOW"
            end if
        end tell
        """

        guard let output = runAppleScript(script), !output.contains("ERROR") else {
            return nil
        }

        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        guard parts.count == 4 else { return nil }

        // AppleScript bounds 格式为 {left, top, right, bottom} (以主屏幕左上角为原点)
        let left = parts[0]
        let top = parts[1]
        let right = parts[2]
        let bottom = parts[3]
        let width = right - left
        let height = bottom - top

        guard width > 80, height > 80 else { return nil }

        // 转换为标准 Cocoa 坐标系 (以 Primary Screen 的左下角为全局 (0,0))
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080
        let cocoaY = primaryHeight - bottom

        return CGRect(x: left, y: cocoaY, width: width, height: height)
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

    /// 在 Mail.app 中针对当前选中的邮件打开回复窗口并填入草稿
    public func createReplyInMail(replyBody: String) -> Bool {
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
                set replyMsg to reply theMsg with opening window
                set content of replyMsg to "\(escapedBody)" & return & return & (content of replyMsg)
                activate
                return "OK"
            else
                return "ERROR:NO_SELECTION"
            end if
        end tell
        """

        guard let output = runAppleScript(script) else { return false }
        return output.contains("OK")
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
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)
            return output?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }
}
