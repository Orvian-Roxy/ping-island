import SwiftUI

enum SettingsPanelTheme {
    enum Typography {
        static let headerSize: CGFloat = 15
        static let rowTitleSize: CGFloat = 12
        static let sectionTitleSize: CGFloat = rowTitleSize
        static let rowSubtitleSize: CGFloat = 10
        static let sidebarTitleSize: CGFloat = 12
        static let sidebarSectionSize: CGFloat = 10
        static let controlSize: CGFloat = 10
        static let valueSize: CGFloat = 12

        static let headerWeight: Font.Weight = .semibold
        static let sectionTitleWeight: Font.Weight = .semibold
        static let rowTitleWeight: Font.Weight = .medium
        static let rowSubtitleWeight: Font.Weight = .regular
        static let controlWeight: Font.Weight = .regular
        static let valueWeight: Font.Weight = .regular
    }

    enum Metrics {
        static let groupCornerRadius: CGFloat = 14
        static let sidebarSelectionCornerRadius: CGFloat = 10
        static let sidebarIconCornerRadius: CGFloat = 6
        static let headerIconCornerRadius: CGFloat = 6
        static let controlCornerRadius: CGFloat = 8
        static let rowHorizontalPadding: CGFloat = 16
        static let rowVerticalPadding: CGFloat = 11
        static let rowSpacing: CGFloat = 4
        static let lineAccessoryMinWidth: CGFloat = 36
        static let compactButtonHorizontalPadding: CGFloat = 10
        static let compactButtonVerticalPadding: CGFloat = 6
    }

    static let windowBackground = Color.white
    static let sidebarBackground = Color(red: 0.941, green: 0.941, blue: 0.941)
    static let contentBackground = Color.white
    static let groupBackground = Color(red: 0.965, green: 0.965, blue: 0.965)
    static let selectedRowBackground = Color.black.opacity(0.055)
    static let rowDivider = Color.black.opacity(0.06)
    static let cardStroke = Color.black.opacity(0.055)
    static let primaryText = Color(nsColor: .labelColor)
    static let secondaryText = Color(nsColor: .secondaryLabelColor)
    static let tertiaryText = Color(nsColor: .tertiaryLabelColor)
    static let softControlBackground = Color.black.opacity(0.06)
    static let softControlPressedBackground = Color.black.opacity(0.12)
    static let previewButtonBackground = Color(red: 0.50, green: 0.51, blue: 0.52)
    static let warningButtonBackground = Color(red: 1.0, green: 0.53, blue: 0.16)
}
