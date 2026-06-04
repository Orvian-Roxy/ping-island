import SwiftUI

/// Reusable badge components for session rows.
enum SessionBadgeViews {
    /// Capsule-shaped meta badge with customizable tint and foreground.
    static func metaBadge(
        _ text: String,
        tint: Color,
        foreground: Color = .white.opacity(0.92),
        fontDesign: Font.Design = .default,
        compact: Bool = false
    ) -> some View {
        Text(text)
            .font(.system(size: compact ? 7 : 8, weight: .medium, design: fontDesign))
            .monospacedDigit()
            .foregroundColor(foreground)
            .padding(.horizontal, compact ? 4 : 5)
            .padding(.vertical, compact ? 1 : 2)
            .background(tint)
            .clipShape(Capsule())
    }

    /// Cloud icon badge for remote sessions.
    static func remoteSessionBadge(compact: Bool = false) -> some View {
        Image(systemName: "cloud.fill")
            .font(.system(size: compact ? 8 : 9, weight: .semibold))
            .foregroundColor(.white.opacity(0.9))
            .frame(width: compact ? 18 : 20, height: compact ? 18 : 20)
            .background(Color(red: 0.42, green: 0.70, blue: 0.98).opacity(compact ? 0.22 : 0.26))
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(IslandTheme.surfacePressed, lineWidth: 1)
            )
            .help(AppLocalization.string("远程连接"))
    }
}
