import SwiftUI

/// Centralized color tokens for the island UI.
///
/// Replaces scattered `Color.white.opacity(X)` / `Color.black.opacity(X)` calls
/// with semantic names that can be tuned in one place.
enum IslandTheme {
    // MARK: - Surface (dark background context — notch, floating pet, session list)

    /// Very subtle white fill for secondary backgrounds (cards, list rows).
    static let surfaceSubtle = Color.white.opacity(0.04)

    /// Light white fill for primary interactive surfaces (hover default).
    static let surfaceLight = Color.white.opacity(0.06)

    /// Medium white fill for hover / active states.
    static let surfaceHover = Color.white.opacity(0.08)

    /// Stronger hover state.
    static let surfaceHoverStrong = Color.white.opacity(0.10)

    /// Pressed / selected state.
    static let surfacePressed = Color.white.opacity(0.12)

    /// Even stronger pressed state.
    static let surfacePressedStrong = Color.white.opacity(0.14)

    /// High emphasis surface (e.g. strong hover on selected rows).
    static let surfaceHigh = Color.white.opacity(0.16)

    /// Very high emphasis surface (e.g. active drag targets).
    static let surfaceVeryHigh = Color.white.opacity(0.20)

    /// Background tint for pill-shaped controls.
    static let surfaceTint = Color.white.opacity(0.10)

    /// Very subtle fill (between surfaceSubtle and surfaceLight).
    static let surfaceMicro = Color.white.opacity(0.05)

    /// Fill between surfaceLight and surfaceHover.
    static let surfaceMild = Color.white.opacity(0.07)

    /// Fill between surfaceHover and surfaceHoverStrong.
    static let surfaceMedium = Color.white.opacity(0.09)

    /// Fill between surfaceHoverStrong and surfacePressed.
    static let surfaceWarm = Color.white.opacity(0.11)

    /// Strong overlay for borders on dark content.
    static let overlayStrong = Color.black.opacity(0.80)

    // MARK: - Stroke / Divider

    /// Subtle divider line.
    static let divider = Color.white.opacity(0.06)

    /// Card / group stroke.
    static let stroke = Color.white.opacity(0.08)

    /// Stronger stroke for emphasis.
    static let strokeStrong = Color.white.opacity(0.12)

    // MARK: - Text (on dark backgrounds)

    /// Primary text on dark surfaces (high contrast).
    static let textPrimary = Color.white.opacity(0.92)

    /// Secondary text on dark surfaces.
    static let textSecondary = Color.white.opacity(0.72)

    /// Tertiary / muted text.
    static let textTertiary = Color.white.opacity(0.42)

    /// Placeholder text.
    static let textPlaceholder = Color.white.opacity(0.28)

    // MARK: - Overlay

    /// Dark overlay background (modals, popovers on dark context).
    static let overlayDark = Color.black.opacity(0.92)

    /// Light overlay tint.
    static let overlayLight = Color.black.opacity(0.55)

    /// Subtle overlay for depth.
    static let overlaySubtle = Color.black.opacity(0.35)

    // MARK: - Interactive accents (keep as-is, just rename for consistency)

    /// Soft control background (buttons, toggles).
    static let controlBackground = Color.white.opacity(0.06)

    /// Control pressed state.
    static let controlPressed = Color.white.opacity(0.12)
}
