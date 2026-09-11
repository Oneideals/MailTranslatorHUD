import AppKit

public final class WindowPlacementService {
    public static let shared = WindowPlacementService()

    private init() {}

    /// 计算 HUD 窗口相对 Mail 窗口最佳贴边吸附位置
    public func calculateHUDFrame(mailFrame: CGRect?, preferredWidth: CGFloat = 460) -> NSRect {
        guard let screen = NSScreen.main else {
            return NSRect(x: 200, y: 200, width: preferredWidth, height: 680)
        }

        let visibleFrame = screen.visibleFrame
        let hudWidth = preferredWidth

        // 如果没有 Mail 窗口信息，默认在屏幕右侧居中
        guard let mail = mailFrame else {
            let defaultHeight = min(720, visibleFrame.height - 100)
            let x = visibleFrame.maxX - hudWidth - 24
            let y = visibleFrame.midY - (defaultHeight / 2)
            return NSRect(x: x, y: y, width: hudWidth, height: defaultHeight)
        }

        // 高度与 Mail 窗口高度同步，限制在 [480, visibleFrame.height - 40]
        let targetHeight = max(480, min(mail.height, visibleFrame.height - 40))
        let targetY = max(visibleFrame.minY + 20, min(mail.maxY - targetHeight, visibleFrame.maxY - targetHeight))

        let spacing: CGFloat = 10

        // 方案 1: 尝试吸附在 Mail 窗口右侧
        let rightX = mail.maxX + spacing
        if rightX + hudWidth <= visibleFrame.maxX {
            return NSRect(x: rightX, y: targetY, width: hudWidth, height: targetHeight)
        }

        // 方案 2: 右侧空间不够，尝试吸附在 Mail 窗口左侧
        let leftX = mail.minX - hudWidth - spacing
        if leftX >= visibleFrame.minX {
            return NSRect(x: leftX, y: targetY, width: hudWidth, height: targetHeight)
        }

        // 方案 3: 左右两侧都放不下（Mail 窗口过宽），浮动在屏幕最右侧上层
        let fallbackX = visibleFrame.maxX - hudWidth - 20
        return NSRect(x: fallbackX, y: targetY, width: hudWidth, height: targetHeight)
    }
}
