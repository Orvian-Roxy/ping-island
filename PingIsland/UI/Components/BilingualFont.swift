import SwiftUI

enum BilingualFontStyle {
    case regular
    case medium
    case semibold
}

enum BilingualFont {
    /// SFNSMono Semibold for English text
    static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        Font.custom("SFNSMono", size: size).weight(weight)
    }

    /// PingFang SC Semibold for Chinese text
    static func pingFang(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        Font.custom("PingFang SC", size: size).weight(weight)
    }

    /// SF Pro Text Semibold for numbers
    static func sfProText(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        Font.custom("SF Pro Text", size: size).weight(weight)
    }

    /// Auto-detect language and return appropriate font
    static func font(_ text: String, size: CGFloat, style: BilingualFontStyle = .semibold) -> Font {
        let effectiveSize = containsChinese(text) ? size - 1 : size
        if containsChinese(text) {
            return pingFang(effectiveSize, weight: style.fontWeight)
        }
        return mono(effectiveSize, weight: style.fontWeight)
    }

    /// Font for mixed content (English + Chinese)
    static func mixed(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        // Use system font as fallback for mixed content
        return .system(size: size, weight: weight, design: .default)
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
