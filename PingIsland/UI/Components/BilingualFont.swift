import SwiftUI

enum BilingualFontStyle {
    case regular
    case medium
    case semibold
}

enum BilingualFont {
    /// SF Mono Semibold for English text (system monospaced font)
    static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// PingFang SC Semibold for Chinese text
    static func pingFang(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        Font.custom("PingFangSC-Semibold", size: size)
    }

    /// SF Pro Text Semibold for numbers
    static func sfProText(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    /// Auto-detect language and return appropriate font
    /// - Parameters:
    ///   - chineseReduction: How much smaller Chinese text should be (default 1px)
    static func font(_ text: String, size: CGFloat, style: BilingualFontStyle = .semibold, chineseReduction: CGFloat = 1) -> Font {
        let effectiveSize = containsChinese(text) ? size - chineseReduction : size
        if containsChinese(text) {
            return pingFang(effectiveSize, weight: style.fontWeight)
        }
        return mono(effectiveSize, weight: style.fontWeight)
    }

    /// Font for mixed content (English + Chinese)
    static func mixed(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    private static func containsChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) ||
            (0x3400...0x4DBF).contains(scalar.value) ||
            (0xF900...0xFAFF).contains(scalar.value)
        }
    }
}

extension BilingualFontStyle {
    var fontWeight: Font.Weight {
        switch self {
        case .regular:
            return .regular
        case .medium:
            return .medium
        case .semibold:
            return .semibold
        }
    }
}
