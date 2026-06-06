//
//  NotchViewModel.swift
//  PingIsland
//
//  State management for the dynamic island
//

import AppKit
import Combine
import SwiftUI

enum NotchStatus: Equatable {
    case closed
    case opened
    case popping
}

enum NotchOpenReason {
    case click
    case notification
    case boot
    case unknown
}

enum NotchContentType: Equatable {
    case instances

    var id: String {
        switch self {
        case .instances: return "instances"
        }
    }
}

@MainActor
class NotchViewModel: ObservableObject {
    // MARK: - Published State

    @Published var status: NotchStatus = .closed
    @Published private(set) var presentationMode: IslandPresentationMode = .docked
    @Published private(set) var detachedDisplayMode: DetachedIslandDisplayMode = .compact
    @Published var openReason: NotchOpenReason = .unknown
    @Published var contentType: NotchContentType = .instances
    @Published var isHovering: Bool = false
    @Published private(set) var openedMeasuredHeight: CGFloat?
    /// Provides current session instances for pre-calculating opened height.
    /// Set by the coordinator during binding.
    var sessionInstancesProvider: (() -> [SessionState])?
    let fullscreenTracker: FullscreenStateTracker

    var isFullscreenEdgeRevealActive: Bool { fullscreenTracker.isEdgeRevealActive }
    var isFullscreenPhysicalNotchCompactActive: Bool { fullscreenTracker.isPhysicalNotchCompactActive }
    var isFullscreenBrowserHiddenActive: Bool { fullscreenTracker.isBrowserHiddenActive }
    var isIdleAutoHiddenActive: Bool { fullscreenTracker.isIdleAutoHiddenActive }
    @Published private(set) var isSettingsPopoverPresented = false
    @Published private(set) var isInlineTextInputActive = false

    // MARK: - Geometry

    @Published private(set) var geometry: NotchGeometry
    let spacing: CGFloat = 12
    @Published private(set) var hasPhysicalNotch: Bool

    private static let defaultClosedHeight = ScreenNotchMetrics.fallbackClosedHeight
    private static let defaultClosedWidth: CGFloat = 205
    /// Wider closed width for built-in displays with physical notch, so pet content
    /// extends beyond the camera housing instead of sitting under it.
    private static let builtinNotchClosedWidth: CGFloat = 245
    // Preserve the visible side rails that the default closed island has beyond
    // the physical camera housing, so mascot/count content never sits under it.
    private static let physicalNotchContentAllowance: CGFloat =
        builtinNotchClosedWidth - ScreenNotchMetrics.fallbackNotchWidth
    private static let detachmentLongPressNarrowedWidthScale: CGFloat = 0.82
    private static let detachmentLongPressMaximumShrink: CGFloat = 56
    @Published private(set) var closedWidth: CGFloat

    var deviceNotchRect: CGRect { geometry.deviceNotchRect }
    var screenRect: CGRect { geometry.screenRect }
    var windowHeight: CGFloat { geometry.windowHeight }
    var closedHeight: CGFloat {
        usesPhysicalNotchClosedPresentation
            ? deviceNotchRect.height
            : detectedClosedHeight
    }
    var usesPhysicalNotchClosedPresentation: Bool {
        hasPhysicalNotch && isFullscreenPhysicalNotchCompactActive
    }
    var closedSize: CGSize {
        if usesPhysicalNotchClosedPresentation {
            return deviceNotchRect.size
        }
        return CGSize(width: closedWidth, height: closedHeight)
    }
    var closedScreenRect: CGRect {
        CGRect(
            x: screenRect.midX - closedSize.width / 2,
            y: screenRect.maxY - closedSize.height,
            width: closedSize.width,
            height: closedSize.height
        )
    }

    private var detectedClosedHeight: CGFloat {
        guard hasPhysicalNotch else { return Self.defaultClosedHeight }
        let systemHeight = ceil(deviceNotchRect.height)
        return systemHeight > 0 ? systemHeight : Self.defaultClosedHeight
    }

    private var detectedClosedWidth: CGFloat {
        Self.detectedClosedWidth(
            deviceNotchRect: deviceNotchRect,
            hasPhysicalNotch: hasPhysicalNotch
        )
    }

    private static func detectedClosedWidth(
        deviceNotchRect: CGRect,
        hasPhysicalNotch: Bool
    ) -> CGFloat {
        guard hasPhysicalNotch else { return defaultClosedWidth }
        let systemWidth = ceil(deviceNotchRect.width)
        guard systemWidth > 0 else { return defaultClosedWidth }
        return max(defaultClosedWidth, systemWidth + physicalNotchContentAllowance)
    }

    private var narrowedClosedWidth: CGFloat {
        if hasPhysicalNotch {
            let systemWidth = ceil(deviceNotchRect.width)
            if systemWidth > 0 {
                return systemWidth
            }
        }

        let baseWidth = detectedClosedWidth
        return max(
            baseWidth * Self.detachmentLongPressNarrowedWidthScale,
            baseWidth - Self.detachmentLongPressMaximumShrink
        )
    }

    private var dockedClosedWidthTarget: CGFloat {
        guard presentationMode == .docked, detachmentTracking != nil else {
            return detectedClosedWidth
        }
        return narrowedClosedWidth
    }

    /// Dynamic opened size based on content type
    var openedSize: CGSize {
        panelSize(for: .docked)
    }

    var detachedSize: CGSize {
        switch detachedDisplayMode {
        case .compact:
            return compactDetachedSize
        case .hoverExpanded:
            return expandedDetachedSize
        }
    }

    func panelSize(for style: IslandOpenedPresentationStyle) -> CGSize {
        let maxAllowedHeight = maximumOpenedHeight

        switch contentType {
        case .instances:
            let fallbackHeight: CGFloat = 170
            let measuredHeight = openedMeasuredHeight ?? fallbackHeight

            switch style {
            case .docked:
                return CGSize(
                    width: min(screenRect.width - 64, 600),
                    height: min(maxAllowedHeight, max(closedHeight + 24, measuredHeight))
                )
            case .detached:
                return CGSize(
                    width: min(screenRect.width - 112, 400),
                    height: min(
                        maxAllowedHeight,
                        max(closedHeight + 24, min(measuredHeight, 300))
                    )
                )
            }
        }
    }

    private var compactDetachedSize: CGSize {
        if AppSettings.notchDisplayMode == .detailed {
            return closedSize
        }

        let orbEdge = max(closedSize.height, 40)
        return CGSize(width: orbEdge, height: orbEdge)
    }

    private var expandedDetachedSize: CGSize {
        let maxAllowedHeight = maximumOpenedHeight
        let fallbackHeight: CGFloat = 220

        return CGSize(
            width: min(screenRect.width - 112, 400),
            height: min(maxAllowedHeight, max(closedHeight + 24, fallbackHeight))
        )
    }

    private var maximumOpenedHeight: CGFloat {
        let maxPanelHeight = CGFloat(AppSettings.maxPanelHeight)
        let screenLimit = screenRect.height - 120

        return min(screenLimit, maxPanelHeight)
    }

    // MARK: - Animation

    var closedNotchResizeAnimation: Animation {
        if isDetachmentNarrowingClosedNotch {
            return .linear(duration: detachmentLongPressNarrowAnimationDuration)
        }
        return .spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
    }

    var isDetachmentNarrowingClosedNotch: Bool {
        presentationMode == .docked && detachmentTracking != nil && status != .opened
    }

    var isDetachmentGestureActive: Bool {
        presentationMode == .docked && detachmentTracking != nil
    }

    // MARK: - Private

    private var cancellables = Set<AnyCancellable>()
    private let events: EventMonitors?
    private let fullscreenRevealZoneHeight: CGFloat = 8
    private let fullscreenRevealZoneHorizontalInset: CGFloat = 36
    private let detachmentLongPressDuration = IslandDetachmentGestureGate.defaultLongPressDuration
    private let detachmentLongPressNarrowAnimationDuration =
        IslandDetachmentGestureGate.defaultLongPressDuration * 20
    private let detachmentLongPressResetDuration: TimeInterval = 0.18
    private let detachmentTapMovementTolerance: CGFloat = 8
    private var detachmentLongPressWorkItem: DispatchWorkItem?

    var onDetachmentRequested: ((IslandDetachmentRequest) -> Void)?
    var onDetachmentUpdated: ((CGPoint) -> Void)?
    var onDetachmentFinished: ((CGPoint?) -> Void)?

    private struct DockedDetachmentTracking {
        let id: UUID
        let source: IslandDetachmentSource
        let startLocation: CGPoint
        var isLongPressSatisfied: Bool
        var hasExceededTapMovementTolerance: Bool
        var hasTriggeredDetachment: Bool
    }

    private var detachmentTracking: DockedDetachmentTracking?

    // MARK: - Initialization

    init(
        deviceNotchRect: CGRect,
        screenRect: CGRect,
        windowHeight: CGFloat,
        hasPhysicalNotch: Bool,
        enableEventMonitoring: Bool = true,
        observeSystemEnvironment: Bool = true,
        fullscreenActivityProvider: @escaping @MainActor (CGRect) -> Bool = FullscreenAppDetector.isFullscreenAppActive,
        hideInFullscreenProvider: @escaping @MainActor () -> Bool = { AppSettings.hideInFullscreen },
        fullscreenBrowserHiddenProvider: @escaping @MainActor (CGRect) -> Bool = FullscreenAppDetector.isFullscreenBrowserActive,
        autoHideWhenIdleProvider: @escaping @MainActor () -> Bool = { AppSettings.autoHideWhenIdle },
        fullscreenStateSettleDelay: TimeInterval = 0.18
    ) {
        self.geometry = NotchGeometry(
            deviceNotchRect: deviceNotchRect,
            screenRect: screenRect,
            windowHeight: windowHeight
        )
        self.hasPhysicalNotch = hasPhysicalNotch
        self.closedWidth = Self.detectedClosedWidth(
            deviceNotchRect: deviceNotchRect,
            hasPhysicalNotch: hasPhysicalNotch
        )
        self.events = enableEventMonitoring ? EventMonitors.shared : nil
        self.fullscreenTracker = FullscreenStateTracker(
            fullscreenActivityProvider: fullscreenActivityProvider,
            fullscreenBrowserHiddenProvider: fullscreenBrowserHiddenProvider,
            hideInFullscreenProvider: hideInFullscreenProvider,
            autoHideWhenIdleProvider: autoHideWhenIdleProvider,
            fullscreenStateSettleDelay: fullscreenStateSettleDelay
        )
        if enableEventMonitoring {
            setupEventHandlers()
        }
        if observeSystemEnvironment {
            observeEnvironment()
        }
        refreshFullscreenPresentationState()
    }

    #if compiler(>=6.3)
    // Keep teardown outside MainActor isolation; Xcode 26 can otherwise abort
    // while destroying this view model in unit-test scope teardown.
    nonisolated deinit {}
    #endif

    func updateScreenGeometry(
        deviceNotchRect: CGRect,
        screenRect: CGRect,
        windowHeight: CGFloat,
        hasPhysicalNotch: Bool
    ) {
        let updatedGeometry = NotchGeometry(
            deviceNotchRect: deviceNotchRect,
            screenRect: screenRect,
            windowHeight: windowHeight
        )
        let geometryChanged = updatedGeometry != geometry || hasPhysicalNotch != self.hasPhysicalNotch
        guard geometryChanged else { return }

        geometry = updatedGeometry
        self.hasPhysicalNotch = hasPhysicalNotch
        openedMeasuredHeight = nil
        syncClosedWidth(animated: false)
        refreshFullscreenPresentationState()
    }

    private func observeEnvironment() {
        fullscreenTracker.observeEnvironment()

        // Forward fullscreen tracker changes to NotchViewModel's objectWillChange
        // so views observing the view model still update.
        fullscreenTracker.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        AppSettings.shared.$maxPanelHeight
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    private func refreshFullscreenPresentationState() {
        let shouldClose = fullscreenTracker.refresh(
            screenRect: screenRect,
            hasPhysicalNotch: hasPhysicalNotch,
            status: status
        )
        if shouldClose {
            isHovering = false
            if status == .opened {
                notchClose()
            }
        }
    }

    func refreshFullscreenPresentationStateForTesting() {
        refreshFullscreenPresentationState()
    }

    // MARK: - Event Handling

    private func setupEventHandlers() {
        guard let events else { return }

        events.mouseLocation
            .throttle(for: .milliseconds(200), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] location in
                self?.handleMouseMove(location)
            }
            .store(in: &cancellables)

        events.mouseDown
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleMouseDown(event)
            }
            .store(in: &cancellables)

        events.mouseDragged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleMouseDragged(event)
            }
            .store(in: &cancellables)

        events.mouseUp
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleMouseUp(event)
            }
            .store(in: &cancellables)
    }

    private func handleMouseMove(_ location: CGPoint) {
        guard presentationMode == .docked else { return }

        let inNotch = isPointInHoverTrigger(location)
        let inOpened = status == .opened && geometry.isPointInOpenedPanel(location, size: openedSize)

        let newHovering = inNotch || inOpened

        // Only update if changed to prevent unnecessary re-renders
        guard newHovering != isHovering else { return }

        isHovering = newHovering
    }

    private func handleMouseDown(_ event: NSEvent) {
        guard presentationMode == .docked else { return }

        if isSettingsPopoverPresented {
            return
        }

        if MouseEventReplay.isReplayed(event) {
            return
        }

        let location = NSEvent.mouseLocation

        switch status {
        case .opened:
            if detachmentTriggerScreenRect.contains(location) {
                beginDockedDetachmentTracking(source: .opened, startLocation: location)
            } else if geometry.isPointOutsidePanel(location, size: openedSize) {
                // The panel window already handles click-through replay for intercepted clicks.
                notchClose()
            }
        case .closed, .popping:
            if petDragTriggerScreenRect.contains(location) {
                beginDockedDetachmentTracking(source: .closed, startLocation: location)
            } else if isPointInHoverTrigger(location) {
                notchOpen(reason: .click, sessionInstances: sessionInstancesProvider?() ?? [])
            }
        }
    }

    private func handleMouseDragged(_ event: NSEvent) {
        guard presentationMode == .docked || detachmentTracking?.hasTriggeredDetachment == true else { return }
        guard var tracking = detachmentTracking else { return }

        let location = NSEvent.mouseLocation

        if !tracking.isLongPressSatisfied {
            let horizontalDistance = abs(location.x - tracking.startLocation.x)
            let verticalDistance = abs(location.y - tracking.startLocation.y)
            if max(horizontalDistance, verticalDistance) > detachmentTapMovementTolerance {
                tracking.hasExceededTapMovementTolerance = true
            }
            detachmentTracking = tracking
            return
        }

        guard IslandDetachmentGestureGate.qualifies(
            start: tracking.startLocation,
            current: location,
            hasSatisfiedLongPress: tracking.isLongPressSatisfied
        ) else {
            detachmentTracking = tracking
            return
        }

        if tracking.hasTriggeredDetachment {
            onDetachmentUpdated?(location)
        } else {
            tracking.hasTriggeredDetachment = true
            onDetachmentRequested?(
                IslandDetachmentRequest(
                    source: tracking.source,
                    dragStartScreenLocation: tracking.startLocation,
                    currentScreenLocation: location
                )
            )
        }

        detachmentTracking = tracking
    }

    private func handleMouseUp(_ event: NSEvent) {
        guard presentationMode == .docked || detachmentTracking?.hasTriggeredDetachment == true else { return }
        guard let tracking = detachmentTracking else { return }

        let location = NSEvent.mouseLocation
        if tracking.hasTriggeredDetachment {
            onDetachmentFinished?(location)
        } else if tracking.source == .closed,
                  !tracking.isLongPressSatisfied,
                  !tracking.hasExceededTapMovementTolerance,
                  petDragTriggerScreenRect.contains(location) {
            notchOpen(reason: .click, sessionInstances: sessionInstancesProvider?() ?? [])
        } else if tracking.source == .opened,
                  !tracking.isLongPressSatisfied,
                  !tracking.hasExceededTapMovementTolerance,
                  detachmentTriggerScreenRect.contains(location) {
            notchClose()
        }

        cancelDockedDetachmentTracking()
    }

    private func beginDockedDetachmentTracking(
        source: IslandDetachmentSource,
        startLocation: CGPoint
    ) {
        cancelDockedDetachmentTracking()

        let trackingID = UUID()
        detachmentTracking = DockedDetachmentTracking(
            id: trackingID,
            source: source,
            startLocation: startLocation,
            isLongPressSatisfied: false,
            hasExceededTapMovementTolerance: false,
            hasTriggeredDetachment: false
        )
        syncClosedWidth(
            animated: true,
            animation: .linear(duration: detachmentLongPressNarrowAnimationDuration)
        )

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, var tracking = self.detachmentTracking, tracking.id == trackingID else { return }
            tracking.isLongPressSatisfied = true
            self.detachmentTracking = tracking
            self.detachmentLongPressWorkItem = nil
            if tracking.source == .opened {
                self.notchClose()
            }
        }
        detachmentLongPressWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + detachmentLongPressDuration, execute: workItem)
    }

    private func cancelDockedDetachmentTracking() {
        detachmentLongPressWorkItem?.cancel()
        detachmentLongPressWorkItem = nil
        detachmentTracking = nil
        syncClosedWidth(
            animated: true,
            animation: .easeOut(duration: detachmentLongPressResetDuration)
        )
    }

    var shouldHideWindowPresentation: Bool {
        if presentationMode == .detached {
            return true
        }
        if isFullscreenBrowserHiddenActive {
            return true
        }
        if isFullscreenEdgeRevealActive && status != .opened {
            return true
        }
        if isIdleAutoHiddenActive && status != .opened {
            return true
        }
        return false
    }

    var shouldHideClosedPresentation: Bool {
        shouldHideWindowPresentation
    }

    var shouldSuppressAutomaticPresentation: Bool {
        presentationMode == .detached
            || isFullscreenBrowserHiddenActive
            || (isFullscreenEdgeRevealActive && status != .opened)
    }

    var closedPresentationOffsetY: CGFloat {
        shouldHideWindowPresentation ? -(closedHeight + 12) : 0
    }

    func isPointInHoverTrigger(_ point: CGPoint) -> Bool {
        if shouldHideClosedPresentation {
            return fullscreenRevealTriggerRect.contains(point)
        }
        return isPointInClosedNotch(point)
    }

    private func isPointInClosedNotch(_ point: CGPoint) -> Bool {
        closedScreenRect.insetBy(dx: -10, dy: -5).contains(point)
    }

    func updateIdleAutoHiddenState(hasVisibleSessionActivity: Bool) {
        fullscreenTracker.updateIdleAutoHidden(hasVisibleSessionActivity: hasVisibleSessionActivity)
    }

    private var fullscreenRevealTriggerRect: CGRect {
        let width = closedSize.width + (fullscreenRevealZoneHorizontalInset * 2)
        return CGRect(
            x: screenRect.midX - width / 2,
            y: screenRect.maxY - fullscreenRevealZoneHeight,
            width: width,
            height: fullscreenRevealZoneHeight
        )
    }

    var detachmentTriggerScreenRect: CGRect {
        geometry.notchScreenRect
    }

    /// Left portion of the notch covering the pet icon — used as the drag-to-detach trigger.
    private var petDragTriggerScreenRect: CGRect {
        let notchRect = geometry.notchScreenRect
        let petWidth = max(0, closedHeight - 12) + 10
        return CGRect(
            x: notchRect.midX - notchRect.width / 2,
            y: notchRect.origin.y,
            width: petWidth,
            height: notchRect.height
        )
    }

    // MARK: - Actions

    func notchOpen(reason: NotchOpenReason = .unknown, sessionInstances: [SessionState] = []) {
        if reason == .notification && shouldSuppressAutomaticPresentation {
            return
        }

        openReason = reason
        if case .instances = contentType {
            openedMeasuredHeight = Self.estimateOpenedPanelHeight(
                sessionInstances: sessionInstances,
                closedHeight: closedHeight
            )
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)) {
            status = .opened
        }
    }

    static func estimateOpenedPanelHeight(
        sessionInstances: [SessionState],
        closedHeight: CGFloat
    ) -> CGFloat {
        // Spacing from SessionListView.listContent VStack(spacing: 4) + padding(.vertical, 4)
        let listSpacing: CGFloat = 4
        let listVerticalPadding: CGFloat = 4
        // Padding from NotchView: .padding([.horizontal, .bottom], isOpened ? 12 : 0)
        let outerPadding: CGFloat = 12

        let count = max(sessionInstances.count, 1)
        let contentHeight = sessionInstances.reduce(CGFloat(0)) { partial, session in
            partial + Self.estimatedRowHeight(for: session)
        } + CGFloat(max(0, count - 1)) * listSpacing + listVerticalPadding * 2

        return closedHeight + contentHeight + outerPadding
    }

    /// Per-row height estimate based on session state.
    /// Mirrors DetachedIslandPanelView.sessionListRowHeight with docked adjustments.
    private static func estimatedRowHeight(for session: SessionState) -> CGFloat {
        if session.needsQuestionResponse || session.needsApprovalResponse || session.needsManualAttention {
            return 80
        }
        if session.phase.isActive {
            return 68
        }
        if session.shouldUseMinimalCompactPresentation || session.usesTitleOnlySubagentPresentation {
            return 42
        }
        return 52
    }

    func notchClose() {
        withAnimation(.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)) {
            status = .closed
        }
        contentType = .instances
        openedMeasuredHeight = nil
        isInlineTextInputActive = false
    }

    func beginDetachedPresentation(contentType: NotchContentType, playSound: Bool = true) {
        detachmentLongPressWorkItem?.cancel()
        detachmentLongPressWorkItem = nil
        detachmentTracking = nil
        syncClosedWidth(animated: false)
        isHovering = false
        detachedDisplayMode = .compact
        openedMeasuredHeight = nil

        self.contentType = .instances
        openReason = .click
        status = .opened
        presentationMode = .detached
        if playSound {
            AppSettings.playDetachedCapsuleSound()
        }
    }

    func setDetachedDisplayMode(_ mode: DetachedIslandDisplayMode) {
        guard presentationMode == .detached else { return }
        guard detachedDisplayMode != mode else { return }
        detachedDisplayMode = mode
        if mode == .compact {
            openedMeasuredHeight = nil
        }
    }

    func redockAfterDetached() {
        cancelDockedDetachmentTracking()
        detachedDisplayMode = .compact
        notchClose()
        presentationMode = .docked
    }

    func notchPop() {
        guard status == .closed else { return }
        status = .popping
    }

    func notchUnpop() {
        guard status == .popping else { return }
        status = .closed
    }

    func setSettingsPopoverPresented(_ isPresented: Bool) {
        isSettingsPopoverPresented = isPresented
    }

    func setInlineTextInputActive(_ isActive: Bool) {
        guard isInlineTextInputActive != isActive else { return }
        isInlineTextInputActive = isActive
    }

    /// Surface manual-attention content through the route resolver.
    /// Approval cards should take priority over the underlying session detail view.
    func presentNotificationAttention(sessionInstances: [SessionState] = []) {
        contentType = .instances
        openedMeasuredHeight = nil
        notchOpen(reason: .notification, sessionInstances: sessionInstances)
    }

    func presentSessionList(reason: NotchOpenReason = .click, sessionInstances: [SessionState] = []) {
        contentType = .instances
        openedMeasuredHeight = nil
        notchOpen(reason: reason, sessionInstances: sessionInstances)
    }

    func toggleSessionList(reason: NotchOpenReason = .click, sessionInstances: [SessionState] = []) {
        if status == .opened,
           reason == .click,
           openReason == .click,
           case .instances = contentType {
            notchClose()
            return
        }

        presentSessionList(reason: reason, sessionInstances: sessionInstances)
    }

    func updateOpenedMeasuredHeight(_ height: CGFloat?) {
        let sanitized = height.map { max(closedHeight, ceil($0)) }

        if let sanitized, let current = openedMeasuredHeight,
           abs(sanitized - current) < 4 {
            return
        }

        guard sanitized != openedMeasuredHeight else { return }
        openedMeasuredHeight = sanitized
    }

    func setManualAttentionActive(_ isActive: Bool) {
        syncClosedWidth(animated: false)
    }

    /// Perform boot animation: expand briefly then collapse
    func performBootAnimation() {
        guard !shouldSuppressAutomaticPresentation else { return }
        notchOpen(reason: .boot)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.openReason == .boot else { return }
            self.notchClose()
        }
    }

    private func syncClosedWidth(
        animated: Bool,
        animation: Animation? = nil
    ) {
        let targetWidth = dockedClosedWidthTarget
        guard closedWidth != targetWidth else { return }

        if animated, let animation {
            withAnimation(animation) {
                closedWidth = targetWidth
            }
        } else {
            closedWidth = targetWidth
        }
    }

#if DEBUG
    func beginDockedDetachmentTrackingForTesting(
        source: IslandDetachmentSource = .closed,
        startLocation: CGPoint = .zero
    ) {
        beginDockedDetachmentTracking(source: source, startLocation: startLocation)
    }

    func cancelDockedDetachmentTrackingForTesting() {
        cancelDockedDetachmentTracking()
    }
#endif
}
