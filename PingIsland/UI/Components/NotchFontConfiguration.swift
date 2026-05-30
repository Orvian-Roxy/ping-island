import SwiftUI

/// 统一管理 notch 面板字体配置
enum NotchFont {
    // MARK: - 关闭状态字体
    static let closedTextSize: CGFloat = 12
    static let closedNumberSize: CGFloat = 11

    // MARK: - 字体方法

    /// 英语文本：SFNSMono Semibold
    static func english(_ size: CGFloat = closedTextSize) -> Font {
        BilingualFont.mono(size, weight: .semibold)
    }

    /// 中文文本：PingFang SC Semibold
    static func chinese(_ size: CGFloat = closedTextSize) -> Font {
        BilingualFont.pingFang(size, weight: .semibold)
    }

    /// 数字：SF Pro Text Semibold
    static func number(_ size: CGFloat = closedNumberSize) -> Font {
        BilingualFont.sfProText(size, weight: .semibold)
    }

    /// 自动检测语言并返回对应字体（关闭 notch: 英文 12px，中文 11px）
    static func auto(_ text: String, size: CGFloat = closedTextSize) -> Font {
        BilingualFont.font(text, size: size, style: .semibold)
    }
}
