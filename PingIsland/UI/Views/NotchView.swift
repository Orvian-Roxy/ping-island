//
//  NotchView.swift
//  PingIsland
//
//  The main dynamic island SwiftUI view with accurate notch shape
//

import AppKit
import CoreGraphics
import SwiftUI

// Corner radius constants
private let cornerRadiusInsets = (
    opened: (top: CGFloat(19), bottom: CGFloat(24)),
    closed: (top: CGFloat(6), bottom: CGFloat(14))
)

/// Keeps the compact center message slightly narrower than the full center slot
/// so the closed notch matches the tighter visual balance used elsewhere.
private let compactCenterContentInset: CGFloat = 14

/// Layout constants for NotchView.
private enum NotchMetrics {
    static let headerSpacing: CGFloat = 8
    static let buttonSize: CGFloat = 28
    static let buttonFontSize: CGFloat = 11
    static let updateDotSize: CGFloat = 7
    static let bellIndicatorSize: CGFloat = 12
    static let overlayHeight: CGFloat = 1
    static let shadowRadius: CGFloat = 5
    static let openedHorizontalPadding: CGFloat = 20
    static let openedBottomPadding: CGFloat = 12
    static let openedContentInitialYOffset: CGFloat = -4
    // Detachment hint
    static let hintArrowWidth: CGFloat = 76
    static let hintArrowHeight: CGFloat = 40
    static let hintFontSize: CGFloat = 12
    static let hintFrameWidth: CGFloat = 242
    static let hintFrameHeight: CGFloat = 118
}

struct OpenedPanelContentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct NotchView: View {
    @ObservedObject var viewModel: NotchViewModel
    @ObservedObject var sessionMonitor: SessionMonitor
    @StateObject private var coordinator = NotchViewCoordinator()
    @ObservedObject private var activityCoordinator = NotchActivityCoordinator.shared
    @ObservedObject private var updateManager = UpdateManager.shared
    @ObservedObject private var screenSelector = ScreenSelector.shared
    // Read settings directly from shared instance — no @ObservedObject, so only
    // properties actually accessed in body trigger re-renders (52 @Published → surgical).
    private var settings: AppSettingsStore { AppSettingsStore.shared }
    @State private var isHovering: Bool = false
    @State private var hasMaskExpanded: Bool = false

    private var petIconSize: CGFloat { 31 }
    private var openedPetIconSize: CGFloat { 40 }

    /// Pre-computed summary of session state in a single pass.
    /// Optimized: no intermediate array allocations — uses counters and running max.
    private struct SessionSummary {
        let isAnyProcessing: Bool
        let hasPendingPermission: Bool
        let hasHumanIntervention: Bool
        let hasManualAttentionIndicator: Bool
        let activeSessionCount: Int
        let hasActiveSession: Bool
        let representativeSession: SessionState?
        let latestHookMessageSession: SessionState?

        init(instances: [SessionState]) {
            var isProcessing = false
            var hasPermission = false
            var hasIntervention = false
            var activeCount = 0
            var hasActive = false
            var bestActive: SessionState?
            var bestAttention: SessionState?
            var bestLatest: SessionState?
            var bestHook: SessionState?

            for session in instances {
                if session.phase == .processing || session.phase == .compacting {
                    isProcessing = true
                }
                if session.needsApprovalResponse {
                    hasPermission = true
                }
                if session.phase == .waitingForInput && session.intervention != nil {
                    hasIntervention = true
                }
                if session.phase.isActive {
                    hasActive = true
                    activeCount += 1
                    if bestActive == nil || session.lastActivity > bestActive!.lastActivity {
                        bestActive = session
                    }
                }
                if session.phase.isActive || session.phase.needsAttention {
                    if session.compactHookMessage != nil {
                        if bestHook == nil || session.lastActivity > bestHook!.lastActivity {
                            bestHook = session
                        }
                    }
                    if session.needsManualAttention {
                        let t = session.attentionRequestedAt ?? session.lastActivity
                        let bestT = bestAttention.flatMap { $0.attentionRequestedAt } ?? .distantPast
                        if bestAttention == nil || t > bestT {
                            bestAttention = session
                        }
                    }
                }
                if bestLatest == nil || session.lastActivity > bestLatest!.lastActivity {
                    bestLatest = session
                }
            }

            self.isAnyProcessing = isProcessing
            self.hasPendingPermission = hasPermission
            self.hasHumanIntervention = hasIntervention
            self.hasManualAttentionIndicator = hasPermission || hasIntervention
            self.activeSessionCount = activeCount
            self.hasActiveSession = hasActive
            self.representativeSession = bestActive ?? bestAttention ?? bestLatest
            self.latestHookMessageSession = bestHook
        }
    }

    private var sessionSummary: SessionSummary {
        SessionSummary(instances: sessionMonitor.instances)
    }

    private var isAnyProcessing: Bool { sessionSummary.isAnyProcessing }
    private var hasPendingPermission: Bool { sessionSummary.hasPendingPermission }
    private var hasHumanIntervention: Bool { sessionSummary.hasHumanIntervention }
    private var hasManualAttentionIndicator: Bool { sessionSummary.hasManualAttentionIndicator }
    private var activeSessionCount: Int { sessionSummary.activeSessionCount }

    private var usageSummaryProviders: [UsageSummaryProvider] {
        UsageSummaryPresenter.providers(
            claudeSnapshot: sessionMonitor.claudeUsageSnapshot,
            codexSnapshot: sessionMonitor.codexUsageSnapshot,
            mode: openedHeaderUsageValueMode,
            locale: settings.locale
        )
    }

    private var openedHeaderUsageValueMode: UsageValueMode {
        isOnBuiltinDisplay ? .remaining : settings.usageValueMode
    }

    private var openedHeaderUsageDisplayStyle: UsageSummaryStripView.DisplayStyle {
        isOnBuiltinDisplay ? .preferredBattery : .numeric
    }

    private var isOnBuiltinDisplay: Bool {
        screenSelector.selectedScreen?.isBuiltinDisplay == true
    }

    private var shouldShowOpenedHeaderUsage: Bool {
        let route = IslandExpandedRouteResolver.resolve(
            surface: .docked,
            trigger: triggerForCurrentPresentation,
            contentType: viewModel.contentType,
            sessions: sessionMonitor.instances,
            activeCompletionNotification: coordinator.activeCompletionNotification
        )

        return UsageSummaryPresenter.shouldShowSummary(
            for: route,
            showUsage: settings.showUsage,
            providers: usageSummaryProviders
        )
    }

    private var shouldHideForIdleState: Bool {
        settings.autoHideWhenIdle
            && !hasActiveSession
            && !hasPendingPermission
            && !hasHumanIntervention
            && !hasCompletedReadyState
            && coordinator.activeCompletionNotification == nil
    }

    private var latestHookMessageSession: SessionState? { sessionSummary.latestHookMessageSession }
    private var hasActiveSession: Bool { sessionSummary.hasActiveSession }

    /// Whether any tracked session completed and is ready for the user to continue.
    private var hasCompletedReadyState: Bool {
        coordinator.hasCompletedReadyState(sessionMonitor: sessionMonitor)
    }

    private var closedIndicatorTone: NotchIndicatorTone {
        if hasHumanIntervention {
            return .intervention
        }
        if hasPendingPermission {
            return .warning
        }
        return .normal
    }

    private var representativeClosedSession: SessionState? {
        sessionSummary.representativeSession
    }

    private var preferredShortcutSession: SessionState? {
        representativeClosedSession ?? latestHookMessageSession
    }

    private var areReminderNotificationsSuppressed: Bool {
        settings.areNotificationsMutedTemporarily
    }

    private var temporaryMuteButtonHelpText: String {
        guard let mutedUntil = settings.temporarilyMuteNotificationsUntil,
              AppSettings.isNotificationMuteActive(until: mutedUntil) else {
            return AppLocalization.string("10 分钟静音通知和声音")
        }

        return AppLocalization.format(
            "通知与声音已静音至 %@，点击恢复",
            formattedTemporaryMuteTime(mutedUntil)
        )
    }

    private var closedMascotStatus: MascotStatus {
        if viewModel.isDetachmentGestureActive {
            return .dragging
        }
        // If any session is actively processing, show working regardless of representative
        if isAnyProcessing {
            return .working
        }
        return MascotStatus.closedNotchStatus(
            representativePhase: representativeClosedSession?.phase,
            hasPendingPermission: hasPendingPermission,
            hasHumanIntervention: hasHumanIntervention
        )
    }

    private func latestMascotSourceSession(from instances: [SessionState]) -> SessionState? {
        IslandMascotResolver.sourceSession(from: instances)
    }

    private static let muteTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private func formattedTemporaryMuteTime(_ date: Date) -> String {
        Self.muteTimeFormatter.locale = settings.locale
        return Self.muteTimeFormatter.string(from: date)
    }

    // MARK: - Sizing

    private var closedNotchSize: CGSize {
        viewModel.closedSize
    }

    private var notchSize: CGSize {
        switch viewModel.status {
        case .closed:
            return closedNotchSize
        case .opened:
            return viewModel.openedSize
        }
    }

    /// Width of the closed content (notch + any expansion)
    private var closedContentWidth: CGFloat {
        closedNotchSize.width
    }

    private var closedInnerWidth: CGFloat {
        max(0, closedContentWidth - (cornerRadiusInsets.closed.bottom * 2))
    }

    private var openedContentLayoutWidth: CGFloat {
        max(0, viewModel.openedSize.width - NotchMetrics.openedHorizontalPadding * 2)
    }

    private var openedContentAvailableHeight: CGFloat {
        max(
            0,
            viewModel.openedSize.height
                - closedNotchSize.height
                - NotchMetrics.openedBottomPadding
                - abs(NotchMetrics.openedContentInitialYOffset)
        )
    }

    // MARK: - Corner Radii

    private var topCornerRadius: CGFloat {
        viewModel.status == .opened
            ? cornerRadiusInsets.opened.top
            : cornerRadiusInsets.closed.top
    }

    private var bottomCornerRadius: CGFloat {
        viewModel.status == .opened
            ? cornerRadiusInsets.opened.bottom
            : cornerRadiusInsets.closed.bottom
    }

    private var currentNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius
        )
    }

    // MARK: - Body

    var body: some View {
        bodyContent
            .offset(y: viewModel.closedPresentationOffsetY)
            .opacity(coordinator.isVisible ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .preferredColorScheme(.dark)
            .onAppear {
                coordinator.bind(viewModel: viewModel, sessionMonitor: sessionMonitor, settings: settings)
                coordinator.onAppear()
            }
            .onDisappear {
                coordinator.onDisappear()
            }
            .onPreferenceChange(OpenedPanelContentHeightPreferenceKey.self) { height in
                guard viewModel.status == .opened else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        viewModel.updateOpenedMeasuredHeight(nil)
                    }
                    return
                }
                // Lock height during open/close animation to prevent the shell
                // from re-targeting mid-flight (vibe-like: shell first, content later).
                guard !viewModel.isAnimating else { return }
                if case .instances = viewModel.contentType {
                    let effectiveHeight = coordinator.activeCompletionNotification == nil
                        ? height
                        : max(height, SessionCompletionNotificationView.minimumContentHeight)
                    let measuredHeight = height > 0
                        ? closedNotchSize.height + effectiveHeight + NotchMetrics.openedBottomPadding
                        : nil
                    viewModel.updateOpenedMeasuredHeight(measuredHeight)
                } else {
                    viewModel.updateOpenedMeasuredHeight(nil)
                }
            }
    }

    private var bodyContent: some View {
        ZStack(alignment: .top) {
            // Outer container does NOT receive hits - only the notch content does
            VStack(spacing: 0) {
                styledNotchLayout
            }

            if coordinator.isShowingDetachmentHint {
                NotchDetachmentHintView()
                    .offset(x: -22, y: 28)
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)),
                            removal: .opacity.animation(.easeOut(duration: 0.18))
                        )
                    )
                    .allowsHitTesting(false)
            }
        }
    }

    private var styledNotchLayout: some View {
        AnimatedShellView(
            status: viewModel.status,
            notchWidth: notchSize.width,
            notchHeight: notchSize.height,
            closedWidth: closedNotchSize.width,
            closedHeight: closedNotchSize.height,
            hasMaskExpanded: hasMaskExpanded,
            isHovering: isHovering,
            isOpenedContentVisible: viewModel.isOpenedContentVisible,
            isOpenedContentSettled: viewModel.isOpenedContentSettled,
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            isBouncing: coordinator.isBouncing
        ) {
            notchLayout
        }
        .onAppear {
            withAnimation(NotchViewModel.islandOpenAnimation) {
                hasMaskExpanded = true
            }
        }
        .onHover { hovering in
            withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                isHovering = hovering
            }
        }
    }

    // MARK: - Notch Layout

    private var isProcessing: Bool {
        activityCoordinator.expandingActivity.show && activityCoordinator.expandingActivity.type == .claude
    }

    /// Whether to show the expanded closed state (processing, pending permission, or waiting for input)
    private var showClosedActivity: Bool {
        isProcessing || hasPendingPermission || hasHumanIntervention || hasCompletedReadyState
    }

    /// Keep the closed notch footprint stable and always show the leading icon.
    private var showsClosedLeadingIcon: Bool {
        viewModel.status != .opened || showClosedActivity
    }

    /// In fullscreen on physical-notch displays, the closed state should visually
    /// collapse back to the native macOS notch with no Island content shown.
    private var shouldHideClosedContent: Bool {
        viewModel.usesPhysicalNotchClosedPresentation && viewModel.status != .opened
    }

    @ViewBuilder
    private var notchLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row - always present, contains pet and spinner that persist across states
            headerRow
                .frame(height: max(24, closedNotchSize.height))
                .zIndex(1)

            // Main content only when opened
            if viewModel.status == .opened && viewModel.isOpenedContentVisible {
                contentView
                    .frame(width: openedContentLayoutWidth) // Fixed width to prevent reflow
                    .opacity(viewModel.isOpenedContentSettled ? 1 : 0.9)
                    .offset(y: viewModel.isOpenedContentSettled ? 0 : NotchMetrics.openedContentInitialYOffset)
                    .zIndex(0)
                    .transition(.identity)
            }
        }
    }

    // MARK: - Header Row (persists across states)

    @ViewBuilder
    private var headerRow: some View {
        Group {
            if shouldHideClosedContent {
                Color.clear
                    // Preserve the native-notch footprint without letting the
                    // empty closed state expand across the whole window.
                    .frame(width: closedInnerWidth, height: closedNotchSize.height)
            } else {
                let petStatus = closedMascotStatus
                HStack(spacing: 0) {
                    // Left side - pet fades out when opened.
                    let petProvider = latestMascotSourceSession(from: sessionMonitor.instances)?.provider
                    MascotView(
                        status: petStatus,
                        provider: petProvider,
                        gifURL: settings.gifURL(for: petStatus, provider: petProvider),
                        isIdleProtectionActive: settings.idleAutoRoutePromptsToTerminalActive,
                        size: petIconSize,
                        showOverlays: false
                    )
                    .frame(width: viewModel.status == .opened ? 0 : sideWidth)
                    .opacity(viewModel.status == .opened || !showsClosedLeadingIcon ? 0 : 1)

                    // Center content
                    if viewModel.status == .opened {
                        openedHeaderContent
                            .opacity(viewModel.isOpenedContentVisible ? 1 : 0)
                    } else {
                        closedCenterContent
                    }

                    // Right side - fades out when opened.
                    ZStack {
                        if hasManualAttentionIndicator {
                            BellIndicatorIcon(size: NotchMetrics.bellIndicatorSize, color: closedIndicatorTone.emphasisColor)
                        } else if activeSessionCount > 0 {
                            SessionCountIndicator(count: activeSessionCount)
                        }
                    }
                    .frame(width: viewModel.status == .opened ? 0 : closedTrailingWidth, alignment: .trailing)
                    .opacity(viewModel.status == .opened ? 0 : 1)
                }
            }
        }
        .frame(height: closedNotchSize.height)
    }

    private var sideWidth: CGFloat {
        max(0, closedNotchSize.height - 12) + 10
    }

    private var closedLeadingWidth: CGFloat {
        sideWidth
    }

    private var closedTrailingWidth: CGFloat {
        sideWidth
    }

    private var closedCenterWidth: CGFloat {
        max(0, closedInnerWidth - closedLeadingWidth - closedTrailingWidth + (coordinator.isBouncing ? 16 : 0))
    }

    private var compactCenterContentWidth: CGFloat {
        max(0, closedCenterWidth - compactCenterContentInset)
    }

    @ViewBuilder
    private var closedCenterContent: some View {
        HStack {
            if hasActiveSession {
                Text("工作中...")
                    .font(NotchFont.english())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(width: compactCenterContentWidth, alignment: .center)
                    .allowsHitTesting(false)
            } else {
                Text("Vibe Island")
                    .font(NotchFont.english())
                    .foregroundStyle(Color(red: 147/255, green: 147/255, blue: 147/255))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(width: compactCenterContentWidth, alignment: .center)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: closedCenterWidth, alignment: .center)
    }

    // MARK: - Opened Header Content

    @ViewBuilder
    private var openedHeaderContent: some View {
        HStack(spacing: NotchMetrics.headerSpacing) {
            if viewModel.openReason == .notification,
               coordinator.activeCompletionNotification != nil {
                let notifProvider = coordinator.activeCompletionNotification?.session.provider
                MascotView(
                    status: .idle,
                    provider: notifProvider,
                    gifURL: settings.gifURL(for: .idle, provider: notifProvider),
                    isIdleProtectionActive: settings.idleAutoRoutePromptsToTerminalActive,
                    size: openedPetIconSize
                )
                .padding(.leading, 14)
            }

            if shouldShowOpenedHeaderUsage {
                UsageSummaryStripView(
                    providers: usageSummaryProviders,
                    inline: true,
                    displayStyle: openedHeaderUsageDisplayStyle,
                    locale: settings.locale
                )
                .padding(.leading, viewModel.openReason == .notification && coordinator.activeCompletionNotification != nil ? 6 : 4)
                .layoutPriority(1)
                .zIndex(200)
            }

            Spacer(minLength: 0)

            NotchTemporaryMuteButton(
                isActive: areReminderNotificationsSuppressed,
                action: { coordinator.activateTemporaryReminderMute(viewModel: viewModel, settings: settings) },
                helpText: temporaryMuteButtonHelpText
            )

            NotchSettingsButton(
                hasUnseenUpdate: updateManager.hasUnseenUpdate,
                action: { coordinator.openSettingsWindow() }
            )
        }
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Content View (Opened State)

    @ViewBuilder
    private var contentView: some View {
        IslandOpenedContentView(
            sessionMonitor: sessionMonitor,
            viewModel: viewModel,
            surface: .docked,
            trigger: triggerForCurrentPresentation,
            style: .docked,
            activeCompletionNotification: coordinator.activeCompletionNotification,
            contentWidthOverride: openedContentLayoutWidth,
            maximumCompletionContentHeight: openedContentAvailableHeight,
            onAttentionActionCompleted: {},
            onCompletionNotificationHoverChanged: { _ in },
            onNavigateCompletionNotification: { session in
                coordinator.clearCompletionNotifications(keepPanelOpen: false)
                Task {
                    _ = await SessionLauncher.shared.activate(session)
                }
            },
            onDismissCompletionNotification: {
                coordinator.clearCompletionNotifications(keepPanelOpen: true)
            }
        )
        .frame(width: openedContentLayoutWidth) // Fixed width to prevent text reflow
        // Removed .id() - was causing view recreation and performance issues
    }

    private var triggerForCurrentPresentation: IslandExpandedTrigger {
        switch viewModel.openReason {
        case .notification:
            return .notification
        case .click, .boot, .unknown:
            return .click
        }
    }

}

/// Isolated animated shell — only depends on animation-relevant value-type props.
/// When `sessionMonitor` updates trigger `NotchView.body` re-evaluation, SwiftUI
/// uses memcmp on this struct's stored properties and skips `body` entirely if unchanged.
private struct AnimatedShellView<Content: View>: View, Equatable {
    let status: NotchStatus
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let closedWidth: CGFloat
    let closedHeight: CGFloat
    let hasMaskExpanded: Bool
    let isHovering: Bool
    let isOpenedContentVisible: Bool
    let isOpenedContentSettled: Bool
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    let isBouncing: Bool
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.status == rhs.status
            && lhs.notchWidth == rhs.notchWidth
            && lhs.notchHeight == rhs.notchHeight
            && lhs.closedWidth == rhs.closedWidth
            && lhs.closedHeight == rhs.closedHeight
            && lhs.hasMaskExpanded == rhs.hasMaskExpanded
            && lhs.isHovering == rhs.isHovering
            && lhs.isOpenedContentVisible == rhs.isOpenedContentVisible
            && lhs.isOpenedContentSettled == rhs.isOpenedContentSettled
            && lhs.topCornerRadius == rhs.topCornerRadius
            && lhs.bottomCornerRadius == rhs.bottomCornerRadius
            && lhs.isBouncing == rhs.isBouncing
    }

    private var isOpened: Bool { status == .opened }

    private var notchShape: NotchShape {
        NotchShape(topCornerRadius: topCornerRadius, bottomCornerRadius: bottomCornerRadius)
    }

    private var horizontalInset: CGFloat {
        isOpened ? cornerRadiusInsets.opened.top : cornerRadiusInsets.closed.bottom
    }

    var body: some View {
        // Fixed container at maximum size — content layouts only once.
        // Animation drives the mask rect (GPU compositing, zero layout cost).
        content()
            .frame(width: notchWidth, alignment: .top)
            .padding(.horizontal, horizontalInset)
            .padding(.bottom, isOpened ? NotchMetrics.openedBottomPadding : 0)
            .background(.black)
            .mask(
                Rectangle()
                    .frame(
                        width: isOpened ? notchWidth : closedWidth,
                        height: isOpened ? notchHeight : closedHeight
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
            .clipShape(notchShape)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(.black)
                    .frame(height: NotchMetrics.overlayHeight)
                    .padding(.horizontal, topCornerRadius)
            }
            .compositingGroup()
            .shadow(color: shadowColor, radius: NotchMetrics.shadowRadius)
            .frame(width: notchWidth, height: isOpened ? notchHeight : closedHeight, alignment: .top)
            .scaleEffect(x: hasMaskExpanded ? 1 : 0.333, y: 1, anchor: .center)
            .animation(.spring(response: 0.3, dampingFraction: 0.5), value: isBouncing)
            .contentShape(Rectangle())
    }

    private var shadowColor: Color {
        (isOpened || isHovering) ? Color.black.opacity(0.7) : .clear
    }
}

private struct NotchDetachmentHintView: View {
    @State private var isArrowNudging = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            StraightDetachHintArrow()
                .stroke(
                    Color.white.opacity(0.86),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                )
                .frame(width: NotchMetrics.hintArrowWidth, height: NotchMetrics.hintArrowHeight)
                .offset(
                    x: -36 + (isArrowNudging ? -4 : 4),
                    y: 2 + (isArrowNudging ? -3 : 3)
                )
                .onAppear {
                    isArrowNudging = false
                    withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                        isArrowNudging = true
                    }
                }
                .onDisappear {
                    isArrowNudging = false
                }

            Text(appLocalized: "拖动宠物，让宠物离岛工作")
                .font(.system(size: NotchMetrics.hintFontSize, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(0.96))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.black.opacity(0.88))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(IslandTheme.surfaceHoverStrong, lineWidth: 1)
                        )
                )
                .offset(y: 62)
        }
        .frame(width: NotchMetrics.hintFrameWidth, height: NotchMetrics.hintFrameHeight, alignment: .topTrailing)
        .shadow(color: Color.black.opacity(0.22), radius: 14, y: 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(AppLocalization.string("拖动宠物，让宠物离岛工作")))
    }
}

private struct StraightDetachHintArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let start = CGPoint(x: rect.maxX - 14, y: rect.maxY - 14)
        let end = CGPoint(x: rect.minX + 14, y: rect.minY + 16)

        path.move(to: start)
        path.addQuadCurve(
            to: end,
            control: CGPoint(x: rect.midX + 4, y: rect.midY + 6)
        )

        path.move(to: end)
        path.addLine(to: CGPoint(x: end.x + 12, y: end.y - 2))

        path.move(to: end)
        path.addLine(to: CGPoint(x: end.x + 6, y: end.y + 11))

        return path
    }
}

private struct NotchSettingsButton: View {
    let hasUnseenUpdate: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: NotchMetrics.buttonFontSize, weight: .semibold))
                    .foregroundStyle(isHovering ? .black : .white.opacity(0.92))
                    .frame(width: NotchMetrics.buttonSize, height: NotchMetrics.buttonSize)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isHovering ? Color.white.opacity(0.95) : Color.white.opacity(0.1))
                    )

                if hasUnseenUpdate {
                    Circle()
                        .fill(TerminalColors.green)
                        .frame(width: NotchMetrics.updateDotSize, height: NotchMetrics.updateDotSize)
                        .overlay(
                            Circle()
                                .stroke(Color.black, lineWidth: 1.5)
                        )
                        .offset(x: 1, y: -1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("设置")
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }
}

private struct NotchTemporaryMuteButton: View {
    let isActive: Bool
    let action: () -> Void
    let helpText: String

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isActive ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: NotchMetrics.buttonFontSize, weight: .semibold))
                .foregroundStyle(iconForegroundStyle)
                .frame(width: NotchMetrics.buttonSize, height: NotchMetrics.buttonSize)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(backgroundFillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(borderColor, lineWidth: isActive ? 1 : 0)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }

    private var iconForegroundStyle: AnyShapeStyle {
        if isActive {
            return AnyShapeStyle(Color.white.opacity(isHovering ? 0.8 : 0.6))
        }
        return AnyShapeStyle(isHovering ? Color.black : IslandTheme.textPrimary)
    }

    private var backgroundFillColor: Color {
        if isActive {
            return isHovering ? IslandTheme.surfacePressed : IslandTheme.surfaceLight
        }
        return isHovering ? Color.white.opacity(0.95) : Color.white.opacity(0.1)
    }

    private var borderColor: Color {
        if isActive {
            return isHovering ? IslandTheme.surfaceVeryHigh : IslandTheme.surfacePressed
        }
        return .clear
    }
}

private struct SessionCountIndicator: View {
    let count: Int
    private let closedNotchRightShift: CGFloat = 4

    var body: some View {
        PixelNumberView(
            value: count,
            color: .white.opacity(0.92),
            fontSize: NotchFont.closedNumberSize,
            weight: .semibold,
            tracking: count >= 10 ? -0.15 : -0.05
        )
        .frame(minWidth: 18)
        .offset(x: closedNotchRightShift)
    }
}

private struct ClosedNotchUsageRemainingIndicator: View {
    let providerTitle: String?
    let window: UsageSummaryWindow
    private let closedNotchRightShift: CGFloat = 4

    var body: some View {
        Text(remainingText)
            .font(NotchFont.number())
            .foregroundStyle(color(for: window.severity))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .frame(minWidth: 28, alignment: .trailing)
            .offset(x: closedNotchRightShift)
            .help(helpText)
            .accessibilityLabel(Text(helpText))
    }

    private var remainingPercentage: Int {
        Int(max(0, window.remainingPercentage).rounded())
    }

    private var remainingText: String {
        "\(remainingPercentage)%"
    }

    private var helpText: String {
        let title = providerTitle ?? ""
        let prefix = title.isEmpty ? window.label : "\(title) \(window.label)"
        return "\(prefix) \(remainingText) \(AppLocalization.string("剩余"))"
    }

    private func color(for severity: UsageSummarySeverity) -> Color {
        switch severity {
        case .healthy:
            return IslandStatusColors.success
        case .warning:
            return IslandStatusColors.warning
        case .critical:
            return IslandStatusColors.error
        }
    }
}

// MARK: - NotchIndicatorTone (moved from NotchHeaderView)

enum NotchIndicatorTone: Equatable {
    case normal
    case claude
    case codebuddy
    case codex
    case qoder
    case warning
    case intervention

    var emphasisColor: Color {
        switch self {
        case .normal:
            return TerminalColors.green
        case .claude:
            return Color(red: 0.98, green: 0.73, blue: 0.30)
        case .codebuddy:
            return TerminalColors.codebuddy
        case .codex:
            return TerminalColors.blue
        case .qoder:
            return Color(red: 0.12, green: 0.88, blue: 0.56)
        case .warning:
            return Color(red: 1.0, green: 0.66, blue: 0.18)
        case .intervention:
            return TerminalColors.prompt
        }
    }
}

private struct BellIndicatorIcon: View {
    let size: CGFloat
    let color: Color

    init(size: CGFloat = 14, color: Color = TerminalColors.prompt) {
        self.size = size
        self.color = color
    }

    var body: some View {
        Image(systemName: "bell.fill")
            .font(.system(size: size - 2, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
    }
}

struct PermissionIndicatorIcon: View {
    let size: CGFloat
    let color: Color

    init(size: CGFloat = 14, color: Color = TerminalColors.prompt) {
        self.size = size
        self.color = color
    }

    var body: some View {
        Image(systemName: "bell.fill")
            .font(.system(size: size - 2, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
    }
}
