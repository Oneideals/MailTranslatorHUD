import AppKit

public final class WindowPlacementService {
    public static let shared = WindowPlacementService()

    private init() {}

    /// 计算 HUD 窗口相对 Mail 窗口最佳贴边吸附位置 (精准对齐、消除重叠、适配多显示器)
    public func calculateHUDFrame(mailFrame: CGRect?, preferredWidth: CGFloat = 460) -> NSRect {
        // 优先定位 Mail 窗口所在的那块显示器，避免多屏环境下跨屏错位与重叠
        let targetScreen: NSScreen
        if let mail = mailFrame {
            let mailCenter = CGPoint(x: mail.midX, y: mail.midY)
            if let matched = NSScreen.screens.first(where: { $0.frame.contains(mailCenter) }) {
                targetScreen = matched
            } else if let intersected = NSScreen.screens.first(where: { $0.frame.intersects(mail) }) {
                targetScreen = intersected
            } else {
                targetScreen = NSScreen.main ?? NSScreen.screens.first!
            }
        } else {
            targetScreen = NSScreen.main ?? NSScreen.screens.first!
        }

        let visibleFrame = targetScreen.visibleFrame
        let hudWidth = preferredWidth

        // 如果没有 Mail 窗口信息，默认在当前屏幕右侧垂直居中
        guard let mail = mailFrame else {
            let defaultHeight = min(720, visibleFrame.height - 80)
            let x = visibleFrame.maxX - hudWidth - 20
            let y = visibleFrame.midY - (defaultHeight / 2)
            return NSRect(x: x, y: y, width: hudWidth, height: defaultHeight)
        }

        // 垂直几何对齐：使浮窗顶部与 Mail 窗口顶部完全水平平齐，高度自适应贴合
        let topY = min(mail.maxY, visibleFrame.maxY)
        let targetHeight = max(460, min(mail.height, visibleFrame.height))
        let targetY = max(visibleFrame.minY, topY - targetHeight)

        // 水平几何吸附：间距 8pt（与 macOS 窗口自带环境光阴影自然衔接，不压叠、不生硬）
        let spacing: CGFloat = 8
        let spaceOnRight = visibleFrame.maxX - mail.maxX
        let spaceOnLeft = mail.minX - visibleFrame.minX

        // 方案 1: 右侧空间充足，贴合吸附在 Mail 窗口右边缘
        if spaceOnRight >= hudWidth + spacing {
            return NSRect(x: mail.maxX + spacing, y: targetY, width: hudWidth, height: targetHeight)
        }

        // 方案 2: 右侧放不下但左侧空间充足，贴合吸附在 Mail 窗口左边缘
        if spaceOnLeft >= hudWidth + spacing {
            return NSRect(x: mail.minX - hudWidth - spacing, y: targetY, width: hudWidth, height: targetHeight)
        }

        // 方案 3: Mail 窗口很宽两边都略紧时，择空间更大的一侧停靠，严禁粗暴压在邮件窗口主体上
        if spaceOnRight >= spaceOnLeft {
            let rightX = max(visibleFrame.minX, visibleFrame.maxX - hudWidth)
            return NSRect(x: rightX, y: targetY, width: hudWidth, height: targetHeight)
        } else {
            let leftX = min(visibleFrame.maxX - hudWidth, visibleFrame.minX)
            return NSRect(x: leftX, y: targetY, width: hudWidth, height: targetHeight)
        }
    }
}
