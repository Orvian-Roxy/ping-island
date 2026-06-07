import SwiftUI
import Foundation

private struct MascotAnimationsEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var mascotAnimationsEnabled: Bool {
        get { self[MascotAnimationsEnabledKey.self] }
        set { self[MascotAnimationsEnabledKey.self] = newValue }
    }
}

// MARK: - MascotClient (session identification)

enum MascotClient: String, CaseIterable, Identifiable, Sendable {
    case claude
    case codex
    case gemini
    case hermes
    case qwen
    case openclaw
    case opencode
    case cursor
    case qoder
    case codebuddy
    case trae
    case copilot
    case kimi

    static let allCases: [MascotClient] = [
        .claude, .codex, .gemini, .hermes, .qwen, .openclaw,
        .opencode, .cursor, .qoder, .codebuddy, .copilot, .kimi,
    ]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .hermes: return "Hermes Agent"
        case .qwen: return "Qwen Code"
        case .openclaw: return "OpenClaw"
        case .opencode: return "OpenCode"
        case .cursor: return "Cursor"
        case .qoder: return "Qoder"
        case .codebuddy: return "CodeBuddy"
        case .trae: return "Trae"
        case .copilot: return "Copilot"
        case .kimi: return "Kimi CLI"
        }
    }

    var subtitle: String {
        switch self {
        case .claude: return "Claude Hooks 与默认 Claude Code 会话"
        case .codex: return "Codex App 与 Codex CLI"
        case .gemini: return "Gemini CLI hooks 与默认 Gemini CLI 会话"
        case .hermes: return "Hermes plugin hooks 与翼盔信使狐"
        case .qwen: return "Qwen Code 官方 hooks 与薄荷围巾卡皮巴拉"
        case .openclaw: return "OpenClaw Gateway hooks 与默认小龙虾形象"
        case .opencode: return "OpenCode 插件 hooks 会话"
        case .cursor: return "Cursor IDE 中的 Claude 会话"
        case .qoder: return "Qoder、QoderWork 与 JetBrains 插件"
        case .codebuddy: return "CodeBuddy、WorkBuddy 客户端"
        case .trae: return "Trae IDE 中的 Claude 会话"
        case .copilot: return "GitHub Copilot Hooks 客户端"
        case .kimi: return "Kimi CLI 官方 hooks 与默认 Kimi 形象"
        }
    }

    nonisolated init(provider: SessionProvider) {
        switch provider {
        case .codex: self = .codex
        case .claude: self = .claude
        case .copilot: self = .copilot
        case .kimi: self = .kimi
        case .gemini: self = .gemini
        }
    }

    nonisolated init(clientInfo: SessionClientInfo, provider: SessionProvider) {
        if let profileID = clientInfo.resolvedProfile(for: provider)?.id {
            let resolvedClient: MascotClient? = switch profileID {
            case "cursor": .cursor
            case "hermes": .hermes
            case "qwen-code": .qwen
            case "openclaw": .openclaw
            case "opencode": .opencode
            case "qoder", "qoderwork", "qoder-cli", "jb-plugin": .qoder
            case "codebuddy", "codebuddy-cli": .codebuddy
            case "gemini": .gemini
            case "trae": .trae
            case "codex-app", "codex-cli": .codex
            case "kimi": .kimi
            default: nil
            }
            if let resolvedClient { self = resolvedClient; return }
        }

        switch clientInfo.brand {
        case .codebuddy: self = .codebuddy
        case .codex: self = .codex
        case .gemini: self = .gemini
        case .hermes: self = .hermes
        case .qwen: self = .qwen
        case .opencode: self = .opencode
        case .qoder: self = .qoder
        case .copilot: self = .copilot
        case .kimi: self = .kimi
        case .claude:
            switch provider {
            case .codex: self = .codex
            case .copilot: self = .copilot
            case .claude: self = .claude
            case .kimi: self = .kimi
            case .gemini: self = .gemini
            }
        case .neutral:
            if clientInfo.resolvedProfile(for: provider)?.id == "openclaw" { self = .openclaw; return }
            if clientInfo.resolvedProfile(for: provider)?.id == "hermes" { self = .hermes; return }
            if clientInfo.resolvedProfile(for: provider)?.id == "qwen-code" { self = .qwen; return }
            switch provider {
            case .codex: self = .codex
            case .copilot: self = .copilot
            case .claude: self = .claude
            case .kimi: self = .kimi
            case .gemini: self = .gemini
            }
        }
    }
}

extension SessionState {
    nonisolated var mascotClient: MascotClient {
        MascotClient(clientInfo: clientInfo, provider: provider)
    }
}

// MARK: - MascotStatus

extension MascotStatus {
    init(session: SessionState) {
        switch session.phase {
        case .processing, .compacting:
            self = .working
        case .waitingForApproval:
            self = .warning
        case .waitingForInput:
            self = session.intervention != nil ? .warning : .idle
        case .idle, .ended:
            self = .idle
        }
    }
}

// MARK: - MascotView

struct MascotView: View {
    @Environment(\.mascotAnimationsEnabled) private var mascotAnimationsEnabled

    let status: MascotStatus
    let provider: SessionProvider?
    /// Pre-resolved GIF URL. Caller computes from AppSettingsStore.gifURL(for:provider:).
    let gifURL: URL?
    /// Whether idle-protection overlay is active. Caller reads from settings.
    let isIdleProtectionActive: Bool
    var size: CGFloat = 40
    var animationTime: TimeInterval?
    var showOverlays: Bool = true
    var animationLevel: EnergyAnimationLevel = .full

    init(
        status: MascotStatus,
        provider: SessionProvider? = nil,
        gifURL: URL? = nil,
        isIdleProtectionActive: Bool = false,
        size: CGFloat = 40,
        animationTime: TimeInterval? = nil,
        showOverlays: Bool = true,
        animationLevel: EnergyAnimationLevel = .full
    ) {
        self.status = status
        self.provider = provider
        self.gifURL = gifURL
        self.isIdleProtectionActive = isIdleProtectionActive
        self.size = size
        self.animationTime = animationTime
        self.showOverlays = showOverlays
        self.animationLevel = animationLevel
    }

    var body: some View {
        ZStack {
            if let gifURL {
                gifScene(fileURL: gifURL)
            } else {
                // No custom folder selected — show placeholder
                Circle()
                    .fill(Color.white.opacity(0.08))
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: "pawprint.fill")
                            .font(.system(size: max(12, size * 0.4)))
                            .foregroundColor(.white.opacity(0.4))
                    )
            }

            if isIdleProtectionActive {
                IdleProtectionMascotOverlay(size: size, time: nil, animationLevel: animationLevel)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .accessibilityLabel(accessibilityLabel(isIdleProtectionActive: isIdleProtectionActive))
    }

    private func gifScene(fileURL: URL) -> some View {
        ZStack {
            if showOverlays && status == .warning {
                AlertHalo(tint: .orange, size: size, time: nil, animationLevel: animationLevel)
            }
            AnimatedGIFView(fileURL: fileURL, size: size, staticTime: effectiveAnimationTime)
            if showOverlays && status == .idle {
                FloatingZOverlay(size: size, time: nil, animationLevel: animationLevel)
            }
        }
    }

    private func accessibilityLabel(isIdleProtectionActive: Bool) -> String {
        let statusText = status.displayName
        if isIdleProtectionActive {
            return "\(statusText) 空闲保护中"
        }
        return statusText
    }

    private var effectiveAnimationTime: TimeInterval? {
        if let animationTime { return animationTime }
        guard mascotAnimationsEnabled else { return 0 }
        return animationLevel == .staticFrames ? 0 : nil
    }
}

// MARK: - Overlays

private struct AlertHalo: View {
    let tint: Color
    let size: CGFloat
    var time: TimeInterval?
    var animationLevel: EnergyAnimationLevel = .full
    private static let updateInterval: TimeInterval = 0.10

    var body: some View {
        if let time {
            haloBody(time: time)
        } else if animationLevel == .staticFrames {
            haloBody(time: 0)
        } else {
            TimelineView(.periodic(from: .now, by: effectiveUpdateInterval)) { context in
                haloBody(time: context.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private var effectiveUpdateInterval: TimeInterval {
        switch animationLevel {
        case .full: Self.updateInterval
        case .reduced: Self.updateInterval * 2.5
        case .staticFrames: Self.updateInterval
        }
    }

    private func haloBody(time: TimeInterval) -> some View {
        let pulse = CGFloat(sin(time * 6) * 0.5 + 0.5)
        return Circle()
            .fill(tint.opacity(0.10 + pulse * 0.12))
            .frame(width: size * (0.78 + pulse * 0.10))
            .blur(radius: size * 0.07)
    }
}

private struct FloatingZOverlay: View {
    let size: CGFloat
    var time: TimeInterval?
    var animationLevel: EnergyAnimationLevel = .full
    private static let updateInterval: TimeInterval = 0.08

    var body: some View {
        if let time {
            overlayBody(time: time)
        } else if animationLevel == .staticFrames {
            overlayBody(time: 0)
        } else {
            TimelineView(.periodic(from: .now, by: effectiveUpdateInterval)) { context in
                overlayBody(time: context.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private var effectiveUpdateInterval: TimeInterval {
        switch animationLevel {
        case .full: Self.updateInterval
        case .reduced: Self.updateInterval * 2.5
        case .staticFrames: Self.updateInterval
        }
    }

    private func overlayBody(time: TimeInterval) -> some View {
        let cycle = 2.9
        let baseProgress = wrappedProgress((time / cycle).truncatingRemainder(dividingBy: 1))

        return ZStack(alignment: .topLeading) {
            ForEach(floatingZConfigs.indices, id: \.self) { index in
                let config = floatingZConfigs[index]
                let progress = wrappedProgress(baseProgress + config.phaseOffset)
                let visibility = floatingZVisibility(progress: progress)

                if visibility > 0.01 {
                    let fontSize = max(6, size * CGFloat(config.fontScale + progress * 0.08))
                    let xOffset = size * CGFloat(config.startX + progress * config.travelX)
                    let yOffset = size * CGFloat(config.startY - progress * config.travelY)
                    let opacity = config.maxOpacity * visibility

                    Text("z")
                        .font(.system(size: fontSize, weight: .black, design: .rounded))
                        .foregroundStyle(Color.white.opacity(opacity))
                        .scaleEffect(0.92 + CGFloat(progress) * 0.32)
                        .shadow(color: Color.white.opacity(opacity * 0.18), radius: 1.2, y: 0.8)
                        .offset(x: xOffset, y: yOffset)
                }
            }
        }
        .frame(width: size, height: size, alignment: .topLeading)
    }

    private func wrappedProgress(_ progress: Double) -> Double {
        let wrapped = progress.truncatingRemainder(dividingBy: 1)
        return wrapped >= 0 ? wrapped : wrapped + 1
    }

    private func floatingZVisibility(progress: Double) -> Double {
        let fadeIn = min(max(progress / 0.18, 0), 1)
        let fadeOut = min(max((1 - progress) / 0.34, 0), 1)
        return fadeIn * fadeOut
    }

    private var floatingZConfigs: [FloatingZConfig] {
        [
            FloatingZConfig(phaseOffset: 0.00, fontScale: 0.16, startX: 0.40, startY: 0.28, travelX: 0.18, travelY: 0.24, maxOpacity: 0.44),
            FloatingZConfig(phaseOffset: 0.28, fontScale: 0.21, startX: 0.48, startY: 0.20, travelX: 0.20, travelY: 0.30, maxOpacity: 0.58),
            FloatingZConfig(phaseOffset: 0.56, fontScale: 0.26, startX: 0.56, startY: 0.12, travelX: 0.22, travelY: 0.34, maxOpacity: 0.72),
        ]
    }
}

private struct FloatingZConfig {
    let phaseOffset: Double
    let fontScale: Double
    let startX: Double
    let startY: Double
    let travelX: Double
    let travelY: Double
    let maxOpacity: Double
}

private struct IdleProtectionMascotOverlay: View {
    let size: CGFloat
    var time: TimeInterval?
    var animationLevel: EnergyAnimationLevel = .full
    private static let updateInterval: TimeInterval = 0.12

    var body: some View {
        if let time {
            overlayBody(time: time)
        } else if animationLevel == .staticFrames {
            overlayBody(time: 0)
        } else {
            TimelineView(.periodic(from: .now, by: effectiveUpdateInterval)) { context in
                overlayBody(time: context.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private var effectiveUpdateInterval: TimeInterval {
        switch animationLevel {
        case .full: Self.updateInterval
        case .reduced: Self.updateInterval * 2.5
        case .staticFrames: Self.updateInterval
        }
    }

    private func overlayBody(time: TimeInterval) -> some View {
        let tint = Color(red: 0.24, green: 0.88, blue: 0.48)
        return ZStack(alignment: .bottomTrailing) {
            if size >= 16 {
                IdleProtectionBadge(size: min(14, max(7, size * 0.24)), tint: tint)
                    .offset(x: -size * 0.02, y: -size * 0.02)
                    .shadow(color: tint.opacity(0.34), radius: size * 0.08)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size, height: size, alignment: .bottomTrailing)
        .allowsHitTesting(false)
    }
}

private struct IdleProtectionBadge: View {
    let size: CGFloat
    let tint: Color

    var body: some View {
        Image(systemName: "shield.fill")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
    }
}
