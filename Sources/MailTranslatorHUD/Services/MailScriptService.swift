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
        return !apps.isEmpty
    }

    /// 获取 Mail.app 当前最前端窗口的 Bounds (基于 macOS 屏幕坐标系: 左下角为原点)
    public func getMailWindowFrame() -> CGRect? {
        let script = """
        tell application "Mail"
            if (count of windows) > 0 then
                set winBounds to bounds of window 1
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

        guard width > 50, height > 50 else { return nil }

        // 转换为 Cocoa 坐标系 (左下角为原点)
        let screenHeight = NSScreen.main?.frame.height ?? 1080
        let cocoaY = screenHeight - bottom

        return CGRect(x: left, y: cocoaY, width: width, height: height)
    }

    /// 从 Mail.app 提取当前选中的邮件详情
    public func fetchSelectedMail() throws -> (subject: String, sender: String, date: String, content: String) {
        guard isMailRunning() else {
            throw MailScriptError.mailNotRunning
        }

        // 使用特殊分隔符包裹，避免邮件文本中本身包含特殊字符冲突
        let delimiter = "====MT_DELIMITER===="
        let script = """
        tell application "Mail"
            set sel to selection
            if (count of sel) is 0 then
                return "ERROR:NO_SELECTION"
            end if
            set theMsg to item 1 of sel
            set msgSubject to subject of theMsg
            set msgSender to sender of theMsg
            set msgDate to (date received of theMsg) as string
            set msgContent to content of theMsg
            return msgSubject & "\(delimiter)" & msgSender & "\(delimiter)" & msgDate & "\(delimiter)" & msgContent
        end tell
        """

        guard let output = runAppleScript(script) else {
            throw MailScriptError.scriptExecutionFailed("AppleScript 无返回")
        }

        if output.contains("ERROR:NO_SELECTION") {
            throw MailScriptError.noSelection
        }

        let components = output.components(separatedBy: delimiter)
        guard components.count >= 4 else {
            throw MailScriptError.scriptExecutionFailed("解析邮件数据格式失败")
        }

        let subject = components[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = components[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let date = components[2].trimmingCharacters(in: .whitespacesAndNewlines)
        // 拼接剩余部分（防止邮件正文内碰巧存在分隔符）
        let content = components[3...].joined(separator: delimiter).trimmingCharacters(in: .newlines)

        return (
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
            set sel to selection
            if (count of sel) > 0 then
                set theMsg to item 1 of sel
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
    private func runAppleScript(_ source: String) -> String? {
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
