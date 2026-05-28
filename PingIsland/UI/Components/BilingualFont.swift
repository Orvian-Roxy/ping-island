import SwiftUI

enum BilingualFontStyle {
    case regular
    case medium
}

enum BilingualFont {
    static func font(_ text: String, size: CGFloat, style: BilingualFontStyle = .medium) -> Font {
        let effectiveSize = containsChinese(text) ? size - 1 : size
        return .system(size: effectiveSize, design: .default)
    }

    private static func containsChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) ||
            (0x3400...0x4DBF).contains(scalar.value) ||
            (0xF900...0xFAFF).contains(scalar.value)
        }
    }
}
