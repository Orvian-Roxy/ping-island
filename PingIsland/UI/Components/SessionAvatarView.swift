import SwiftUI

/// Avatar with animated status badge for session rows.
struct SessionAvatarView: View {
    let session: SessionState
    let providerColor: Color
    let isWaitingForApproval: Bool
    let mascotGIFURL: URL?
    let isIdleProtectionActive: Bool

    private static let spinnerSymbols = ["·", "✢", "✳", "∗", "✻", "✽"]

    @ObservedObject private var energyGovernor = EnergyGovernor.shared

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(IslandTheme.surfaceSubtle)

            MascotView(
                status: MascotStatus(session: session),
                provider: session.provider,
                gifURL: mascotGIFURL,
                isIdleProtectionActive: isIdleProtectionActive,
                size: 45
            )

            avatarStatusBadge
                .offset(x: 2, y: 2)
        }
        .frame(width: 45, height: 45)
    }

    @ViewBuilder
    private var avatarStatusBadge: some View {
        switch session.phase {
        case .processing, .compacting, .waitingForApproval:
            animatedStatusBadge
        case .waitingForInput:
            Circle()
                .fill(statusAccentColor)
                .frame(width: 10, height: 10)
                .overlay(
                    Circle()
                        .strokeBorder(IslandTheme.overlayStrong, lineWidth: 2)
                )
        case .idle, .ended:
            EmptyView()
        }
    }

    @ViewBuilder
    private var animatedStatusBadge: some View {
        if energyGovernor.policy.animationLevel == .staticFrames {
            statusBadge(symbol: Self.spinnerSymbols[0])
        } else {
            TimelineView(.periodic(from: .now, by: statusBadgeInterval)) { context in
                let phase = Int(context.date.timeIntervalSinceReferenceDate / statusBadgeInterval)
                statusBadge(symbol: Self.spinnerSymbols[phase % Self.spinnerSymbols.count])
            }
        }
    }

    private func statusBadge(symbol: String) -> some View {
        Text(symbol)
            .font(.system(size: 8, weight: .black))
            .foregroundColor(statusAccentColor)
            .frame(width: 14, height: 14)
            .background(IslandTheme.overlayDark)
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(statusAccentColor.opacity(0.35), lineWidth: 1)
            )
    }

    private var statusBadgeInterval: TimeInterval {
        switch energyGovernor.policy.animationLevel {
        case .full:
            0.15
        case .reduced:
            0.375
        case .staticFrames:
            0.15
        }
    }

    private var statusAccentColor: Color {
        if session.needsQuestionResponse {
            return TerminalColors.blue
        }
        if isWaitingForApproval {
            return TerminalColors.amber
        }
        switch session.phase {
        case .processing:
            return providerColor
        case .compacting:
            return TerminalColors.magenta
        case .waitingForInput:
            return TerminalColors.green
        case .idle, .ended:
            return IslandTheme.textPlaceholder
        case .waitingForApproval:
            return TerminalColors.amber
        }
    }
}
