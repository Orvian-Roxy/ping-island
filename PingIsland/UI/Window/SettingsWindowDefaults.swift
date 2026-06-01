import CoreGraphics

enum SettingsWindowDefaults {
    static let sidebarWidth: CGFloat = 232
    static let defaultDetailWidth: CGFloat = 536
    static let defaultContentSize = CGSize(
        width: sidebarWidth + defaultDetailWidth,
        height: 740
    )
}
