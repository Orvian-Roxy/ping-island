import Combine
import SwiftUI

/// Manages all side effects for NotchView using Combine with [weak self] patterns.
/// This prevents SwiftUI's view graph from retaining strong references to
/// ViewModel/SessionMonitor through closure captures.
@MainActor
final class NotchViewCoordinator: ObservableObject {
    private static let temporaryReminderMuteDuration: TimeInterval = 10 * 60
    private static let startupDetachmentHintDelay: TimeInterval = 1.8
    private static let detachmentHintRetryDelay: TimeInterval = 0.75
    private static let completionDisplayDuration: TimeInterval = 30

    // MARK: - Published State (consumed by NotchView for rendering)

    @Published var isVisible: Bool = false
    @Published var isBouncing: Bool = false
    @Published var isShowingDetachmentHint: Bool = false
    @Published var activeCompletionNotification: SessionCompletionNotification?
    @Published var completionNotificationQueue: [SessionCompletionNotification] = []

    // MARK: - Internal Tracking State

    private var previousPendingIds: Set<String> = []
    private var manualAttentionTracker = SessionManualAttentionTracker()
    private var previousWaitingForInputIds: Set<String> = []
    private var waitingForInputTimestamps: [String: Date] = [:]
    private var previousCompletionNotificationPhases: [String: SessionPhase] = [:]
    private var detachmentHintDismissWorkItem: DispatchWorkItem?
    private var detachmentHintPresentationWorkItem: DispatchWorkItem?

    // MARK: - Dependencies (weak to avoid retain cycles)

    private weak var viewModel: NotchViewModel?
    private weak var sessionMonitor: SessionMonitor?
    private weak var settings: AppSettingsStore?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Binding

    func bind(viewModel: NotchViewModel, sessionMonitor: SessionMonitor, settings: AppSettingsStore) {
        self.viewModel = viewModel
        self.sessionMonitor = sessionMonitor
        self.settings = settings
        cancellables.removeAll()

        viewModel.sessionInstancesProvider = { [weak sessionMonitor] in
            sessionMonitor?.instances ?? []
        }

        // MARK: ViewModel subscriptions

        viewModel.$status
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newStatus in
                self?.handleStatusChange(to: newStatus)
            }
            .store(in: &cancellables)

        viewModel.$contentType
            .removeDuplicates(by: { $0.id == $1.id })
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] _ in
                self?.maybePresentNextCompletionNotification()
            }
            .store(in: &cancellables)

        viewModel.fullscreenTracker.$isEdgeRevealActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isActive in
                self?.handleFullscreenEdgeRevealChange(isActive)
            }
            .store(in: &cancellables)

        viewModel.fullscreenTracker.$isBrowserHiddenActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isActive in
                self?.handleFullscreenBrowserHiddenChange(isActive)
            }
            .store(in: &cancellables)

        viewModel.fullscreenTracker.$isIdleAutoHiddenActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isHidden in
                self?.handleIdleAutoHiddenChange(isHidden)
            }
            .store(in: &cancellables)

        viewModel.$presentationMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
            }
            .store(in: &cancellables)

        viewModel.fullscreenTracker.$isPhysicalNotchCompactActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isActive in
                if !isActive {
                    self?.scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
                }
            }
            .store(in: &cancellables)

        // MARK: SessionMonitor subscriptions

        sessionMonitor.$pendingInstances
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                self?.handlePendingSessionsChange(sessions)
            }
            .store(in: &cancellables)

        sessionMonitor.$instances
            .receive(on: DispatchQueue.main)
            .sink { [weak self] instances in
                self?.handleInstancesChange(instances)
            }
            .store(in: &cancellables)

        // MARK: Settings subscriptions

        settings.$autoOpenCompletionPanel
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isEnabled in
                self?.handleAutoOpenCompletionChange(isEnabled)
            }
            .store(in: &cancellables)

        settings.$autoOpenCompactedNotificationPanel
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isEnabled in
                self?.handleAutoOpenCompactedChange(isEnabled)
            }
            .store(in: &cancellables)

        settings.$temporarilyMuteNotificationsUntil
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] mutedUntil in
                self?.handleMuteChange(mutedUntil)
            }
            .store(in: &cancellables)

        settings.$autoHideWhenIdle
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] _ in
                self?.handleProcessingChange()
            }
            .store(in: &cancellables)

        settings.$surfaceMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] _ in
                self?.scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
            }
            .store(in: &cancellables)

        settings.$notchDetachmentHintPending
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] isPending in
                if isPending {
                    self?.scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
                } else {
                    self?.cancelScheduledDetachmentHintPresentation()
                }
            }
            .store(in: &cancellables)

        // MARK: Notification subscriptions

        NotificationCenter.default.publisher(for: .pingIslandOpenSessionListShortcut)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleOpenSessionListShortcut()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .pingIslandPresentNotchDetachmentHint)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.presentDetachmentHintIfNeeded(force: true)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .pingIslandHookWalkthroughDemoShouldCloseNotch)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.closeDockedNotchForHookWalkthroughDemo()
            }
            .store(in: &cancellables)
    }

    // MARK: - Lifecycle

    func onAppear() {
        guard let viewModel, let sessionMonitor, let settings else { return }

        if !SessionMonitor.isRunningUnderXCTest {
            sessionMonitor.startMonitoring()
        }
        viewModel.updateIdleAutoHiddenState(hasVisibleSessionActivity: !shouldHideForIdleState(viewModel: viewModel, sessionMonitor: sessionMonitor, settings: settings))
        isVisible = !viewModel.shouldHideWindowPresentation
        viewModel.setManualAttentionActive(hasManualAttentionIndicator(sessionMonitor: sessionMonitor))
        handleProcessingChange()
        primeStartupPresentationState(sessionMonitor.instances)
        scheduleDetachmentHintPresentationIfNeeded(delay: Self.startupDetachmentHintDelay)
    }

    func onDisappear() {
        cancelScheduledDetachmentHintPresentation()
        viewModel?.sessionInstancesProvider = nil
        cancellables.removeAll()
    }

    // MARK: - Status Change Handler

    private var previousStatus: NotchStatus = .closed

    private func handleStatusChange(to newStatus: NotchStatus) {
        guard let viewModel else { return }
        let oldStatus = previousStatus
        previousStatus = newStatus

        switch newStatus {
        case .opened:
            isVisible = true
            cancelScheduledDetachmentHintPresentation()
            dismissDetachmentHint()
            if oldStatus != .opened, newStatus == .opened {
                recordIslandOpened()
            }
            if viewModel.openReason == .click {
                waitingForInputTimestamps.removeAll()
                clearCompletionNotifications(keepPanelOpen: true)
            }
        case .closed:
            if oldStatus == .opened {
                recordIslandClosed()
            }
            isVisible = !viewModel.shouldHideWindowPresentation
            maybePresentNextCompletionNotification()
            scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
        }
    }

    // MARK: - Instance Change Handlers

    private func handleInstancesChange(_ instances: [SessionState]) {
        guard let viewModel, let sessionMonitor, let settings else { return }
        viewModel.setManualAttentionActive(
            instances.contains { $0.needsApprovalResponse || $0.intervention != nil }
        )
        handleProcessingChange()
        handleManualAttentionChange(instances)
        handleWaitingForInputChange(instances)
        handleCompletionNotificationChange(instances)
    }

    private func handlePendingSessionsChange(_ sessions: [SessionState]) {
        guard let viewModel, let settings else { return }
        let currentIds = Set(sessions.map { $0.stableId })
        let newPendingIds = currentIds.subtracting(previousPendingIds)

        if areReminderNotificationsSuppressed(settings: settings) {
            previousPendingIds = currentIds
            return
        }

        let shouldSuppressAutoOpen = settings.smartSuppression &&
            TerminalVisibilityDetector.isTerminalVisibleOnCurrentSpace()

        if viewModel.shouldSuppressAutomaticPresentation {
            previousPendingIds = currentIds
            return
        }

        if !newPendingIds.isEmpty &&
           viewModel.status == .closed &&
           !shouldSuppressAutoOpen {
            viewModel.notchOpen(reason: .notification, sessionInstances: sessionMonitor?.instances ?? [])
        }

        previousPendingIds = currentIds
    }

    // MARK: - Processing Change

    private func handleProcessingChange() {
        guard let viewModel, let sessionMonitor, let settings else { return }
        let isAnyProcessing = sessionMonitor.instances.contains { $0.phase == .processing || $0.phase == .compacting }
        let hasPendingPermission = sessionMonitor.instances.contains { $0.needsApprovalResponse }
        let hasHumanIntervention = sessionMonitor.instances.contains {
            $0.phase == .waitingForInput && $0.intervention != nil
        }

        viewModel.updateIdleAutoHiddenState(
            hasVisibleSessionActivity: !shouldHideForIdleState(viewModel: viewModel, sessionMonitor: sessionMonitor, settings: settings)
        )

        if viewModel.shouldHideWindowPresentation {
            isVisible = false
            return
        }

        if isAnyProcessing || hasPendingPermission {
            NotchActivityCoordinator.shared.showActivity(type: .claude)
            isVisible = true
        } else if hasHumanIntervention || hasCompletedReadyState(sessionMonitor: sessionMonitor) {
            NotchActivityCoordinator.shared.hideActivity()
            isVisible = true
        } else {
            NotchActivityCoordinator.shared.hideActivity()
            isVisible = true
        }
    }

    // MARK: - Fullscreen/Idle Handlers

    private func handleFullscreenEdgeRevealChange(_ isActive: Bool) {
        guard let viewModel else { return }
        if isActive && viewModel.status != .opened {
            isVisible = false
        } else {
            handleProcessingChange()
            scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
        }
    }

    private func handleFullscreenBrowserHiddenChange(_ isActive: Bool) {
        guard let viewModel else { return }
        if isActive {
            isVisible = false
        } else {
            handleProcessingChange()
            scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
        }
    }

    private func handleIdleAutoHiddenChange(_ isHidden: Bool) {
        guard let viewModel else { return }
        if isHidden && viewModel.status != .opened {
            isVisible = false
        } else {
            handleProcessingChange()
            scheduleDetachmentHintPresentationIfNeeded(delay: Self.detachmentHintRetryDelay)
        }
    }

    // MARK: - Settings Change Handlers

    private func handleAutoOpenCompletionChange(_ isEnabled: Bool) {
        if !isEnabled {
            removeCompletionNotifications(
                matching: { $0 == .completed || $0 == .ended },
                keepPanelOpen: true
            )
        } else {
            maybePresentNextCompletionNotification()
        }
    }

    private func handleAutoOpenCompactedChange(_ isEnabled: Bool) {
        if !isEnabled {
            removeCompletionNotifications(
                matching: { $0 == .compacted },
                keepPanelOpen: true
            )
        } else {
            maybePresentNextCompletionNotification()
        }
    }

    private func handleMuteChange(_ mutedUntil: Date?) {
        guard let viewModel, let settings else { return }
        guard AppSettings.isNotificationMuteActive(until: mutedUntil) else { return }
        clearCompletionNotifications(keepPanelOpen: true)
        if viewModel.openReason == .notification {
            viewModel.presentSessionList(reason: .notification, sessionInstances: sessionMonitor?.instances ?? [])
        }
    }

    // MARK: - Detachment Hint

    private func scheduleDetachmentHintPresentationIfNeeded(force: Bool = false, delay: TimeInterval) {
        guard let settings else { return }
        guard force || settings.notchDetachmentHintPending else {
            cancelScheduledDetachmentHintPresentation()
            return
        }

        detachmentHintPresentationWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self, force] in
            self?.detachmentHintPresentationWorkItem = nil
            self?.presentDetachmentHintIfNeeded(force: force)
        }
        detachmentHintPresentationWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelScheduledDetachmentHintPresentation() {
        detachmentHintPresentationWorkItem?.cancel()
        detachmentHintPresentationWorkItem = nil
    }

    private func presentDetachmentHintIfNeeded(force: Bool = false) {
        guard let viewModel, let settings else { return }
        guard force || settings.notchDetachmentHintPending else { return }
        guard settings.surfaceMode == .notch else { return }
        guard viewModel.presentationMode == .docked else { return }
        guard viewModel.status == .closed else { return }
        guard !shouldHideClosedContent(viewModel: viewModel, sessionMonitor: sessionMonitor) else { return }

        cancelScheduledDetachmentHintPresentation()
        settings.notchDetachmentHintPending = false
        detachmentHintDismissWorkItem?.cancel()

        if !isShowingDetachmentHint {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                isShowingDetachmentHint = true
            }
        }

        let workItem = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.18)) {
                self?.isShowingDetachmentHint = false
            }
        }
        detachmentHintDismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: workItem)
    }

    private func dismissDetachmentHint() {
        detachmentHintDismissWorkItem?.cancel()
        detachmentHintDismissWorkItem = nil
        guard isShowingDetachmentHint else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            isShowingDetachmentHint = false
        }
    }

    // MARK: - Manual Attention

    private func handleManualAttentionChange(_ instances: [SessionState]) {
        guard let viewModel, let settings else { return }
        guard let targetSession = manualAttentionTracker.consumeNewAttentionSession(from: instances) else {
            return
        }

        if areReminderNotificationsSuppressed(settings: settings) {
            return
        }

        clearCompletionNotifications(keepPanelOpen: true)

        if viewModel.shouldSuppressAutomaticPresentation {
            return
        }

        if targetSession.needsApprovalResponse || targetSession.needsQuestionResponse {
            viewModel.presentNotificationAttention(sessionInstances: instances)
            return
        }

        viewModel.presentNotificationAttention(sessionInstances: instances)
    }

    // MARK: - Waiting For Input

    private func handleWaitingForInputChange(_ instances: [SessionState]) {
        // Single pass: collect both waiting and completed IDs
        var allWaitingIds = Set<String>()
        var completedSessions: [SessionState] = []
        for session in instances {
            if session.phase == .waitingForInput {
                allWaitingIds.insert(session.stableId)
            }
            if SessionCompletionStateEvaluator.isCompletedReadySession(session) {
                completedSessions.append(session)
            }
        }
        let newWaitingIds = allWaitingIds.subtracting(previousWaitingForInputIds)

        let completedIds = Set(completedSessions.map(\.stableId))

        let now = Date()
        for session in completedSessions where newWaitingIds.contains(session.stableId) {
            waitingForInputTimestamps[session.stableId] = now
        }

        let staleIds = Set(waitingForInputTimestamps.keys).subtracting(completedIds)
        for staleId in staleIds {
            waitingForInputTimestamps.removeValue(forKey: staleId)
        }

        if !newWaitingIds.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.isBouncing = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.isBouncing = false
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + Self.completionDisplayDuration) { [weak self] in
                self?.handleProcessingChange()
            }
        }

        previousWaitingForInputIds = allWaitingIds
    }

    // MARK: - Completion Notifications

    private func handleCompletionNotificationChange(_ instances: [SessionState]) {
        guard let viewModel, let settings else { return }

        // Build sessionsById once — shared by synchronizeCompletionNotifications and phase tracking
        let sessionsById = Dictionary(uniqueKeysWithValues: instances.map { ($0.stableId, $0) })
        synchronizeCompletionNotifications(with: sessionsById)

        // Build currentPhases in the same pass as the early-return check
        var currentPhases: [String: SessionPhase] = [:]
        currentPhases.reserveCapacity(instances.count)
        for session in instances {
            currentPhases[session.stableId] = session.phase
        }

        if areReminderNotificationsSuppressed(settings: settings) {
            if activeCompletionNotification != nil || !completionNotificationQueue.isEmpty {
                clearCompletionNotifications(keepPanelOpen: true)
            }
            previousCompletionNotificationPhases = currentPhases
            return
        }

        if viewModel.status == .opened && activeCompletionNotification == nil {
            previousCompletionNotificationPhases = currentPhases
            completionNotificationQueue.removeAll()
            return
        }

        let newNotifications = instances
            .compactMap { session -> SessionCompletionNotification? in
                let previousPhase = self.previousCompletionNotificationPhases[session.stableId]

                if self.shouldQueueCompactedNotification(for: session, previousPhase: previousPhase) {
                    return SessionCompletionNotification(session: session, kind: .compacted)
                }
                if self.shouldQueueCompletedNotification(for: session, previousPhase: previousPhase) {
                    return SessionCompletionNotification(session: session, kind: .completed)
                }
                if self.shouldQueueEndedNotification(for: session, previousPhase: previousPhase) {
                    return SessionCompletionNotification(session: session, kind: .ended)
                }
                return nil
            }
            .sorted { $0.session.lastActivity < $1.session.lastActivity }

        for notification in newNotifications {
            enqueueCompletionNotification(notification)
        }

        previousCompletionNotificationPhases = currentPhases
        maybePresentNextCompletionNotification()
    }

    private func shouldQueueCompletedNotification(for session: SessionState, previousPhase: SessionPhase?) -> Bool {
        guard let settings else { return false }
        return SessionCompletionNotificationPolicy.shouldQueueCompletedNotification(
            for: session, previousPhase: previousPhase, isEnabled: settings.autoOpenCompletionPanel
        )
    }

    private func shouldQueueEndedNotification(for session: SessionState, previousPhase: SessionPhase?) -> Bool {
        guard let settings else { return false }
        return SessionCompletionNotificationPolicy.shouldQueueEndedNotification(
            for: session, previousPhase: previousPhase, isEnabled: settings.autoOpenCompletionPanel
        )
    }

    private func shouldQueueCompactedNotification(for session: SessionState, previousPhase: SessionPhase?) -> Bool {
        guard let settings else { return false }
        return SessionCompletionNotificationPolicy.shouldQueueCompactedNotification(
            for: session, previousPhase: previousPhase, isEnabled: settings.autoOpenCompactedNotificationPanel
        )
    }

    private func synchronizeCompletionNotifications(with sessionsById: [String: SessionState]) {

        if let active = activeCompletionNotification {
            if let latest = sessionsById[active.session.stableId] {
                activeCompletionNotification?.session = latest
            } else {
                dismissActiveCompletionNotification(closePanel: false, advanceQueue: true)
            }
        }

        completionNotificationQueue = completionNotificationQueue.compactMap { notification in
            guard let latest = sessionsById[notification.session.stableId] else { return nil }
            var updated = notification
            updated.session = latest
            return updated
        }
    }

    private func enqueueCompletionNotification(_ notification: SessionCompletionNotification) {
        if let active = activeCompletionNotification,
           active.session.stableId == notification.session.stableId {
            activeCompletionNotification?.session = notification.session
            return
        }

        if let queuedIndex = completionNotificationQueue.firstIndex(where: {
            $0.session.stableId == notification.session.stableId
        }) {
            var updated = completionNotificationQueue[queuedIndex]
            updated.session = notification.session
            completionNotificationQueue[queuedIndex] = updated
            return
        }

        completionNotificationQueue.append(notification)
    }

    private func maybePresentNextCompletionNotification() {
        guard let viewModel, let settings else { return }
        guard !areReminderNotificationsSuppressed(settings: settings) else { return }
        guard activeCompletionNotification == nil else { return }
        guard !completionNotificationQueue.isEmpty else { return }
        guard !viewModel.shouldSuppressAutomaticPresentation else { return }
        guard case .instances = viewModel.contentType else { return }

        if viewModel.status == .opened && viewModel.openReason != .notification {
            return
        }

        let nextNotification = completionNotificationQueue.removeFirst()
        activeCompletionNotification = nextNotification

        if viewModel.status != .opened || viewModel.openReason != .notification {
            viewModel.notchOpen(reason: .notification, sessionInstances: sessionMonitor?.instances ?? [])
        }
    }

    func clearCompletionNotifications(keepPanelOpen: Bool) {
        removeCompletionNotifications(matching: { _ in true }, keepPanelOpen: keepPanelOpen)
    }

    private func removeCompletionNotifications(
        matching shouldRemove: (SessionCompletionNotification.Kind) -> Bool,
        keepPanelOpen: Bool
    ) {
        completionNotificationQueue.removeAll { shouldRemove($0.kind) }

        if let activeCompletionNotification, shouldRemove(activeCompletionNotification.kind) {
            dismissActiveCompletionNotification(closePanel: !keepPanelOpen, advanceQueue: true)
        }
    }

    private func dismissActiveCompletionNotification(closePanel: Bool, advanceQueue: Bool) {
        guard let viewModel else { return }

        guard activeCompletionNotification != nil else {
            if advanceQueue {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.maybePresentNextCompletionNotification()
                }
            }
            return
        }

        activeCompletionNotification = nil

        if closePanel,
           viewModel.status == .opened,
           viewModel.openReason == .notification {
            let sessionMonitor = self.sessionMonitor
            let hasPending = sessionMonitor?.instances.contains { $0.needsApprovalResponse } ?? false
            let hasIntervention = sessionMonitor?.instances.contains {
                $0.phase == .waitingForInput && $0.intervention != nil
            } ?? false
            if !hasPending && !hasIntervention {
                viewModel.notchClose()
            }
        }

        if advanceQueue {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.maybePresentNextCompletionNotification()
            }
        }
    }

    // MARK: - Shortcut Actions

    private func handleOpenSessionListShortcut() {
        guard let viewModel, let sessionMonitor else { return }
        NSApp.activate(ignoringOtherApps: true)
        viewModel.toggleSessionList(reason: .click, sessionInstances: sessionMonitor.instances)
    }

    private func closeDockedNotchForHookWalkthroughDemo() {
        guard let viewModel, let settings else { return }
        guard settings.surfaceMode == .notch else { return }
        guard viewModel.presentationMode == .docked else { return }
        guard viewModel.status == .opened else { return }

        viewModel.notchClose()
    }

    // MARK: - Telemetry

    private func recordIslandOpened() {
        guard let viewModel else { return }
        let openSource = telemetryOpenSource(for: viewModel.openReason)
        let contentRoute = telemetryContentRoute(for: viewModel.contentType)
        let presentation = telemetryPresentationMode(viewModel: viewModel)
        Task {
            await TelemetryService.shared.recordIslandOpened(
                openSource: openSource, contentRoute: contentRoute, presentation: presentation
            )
        }
    }

    private func recordIslandClosed() {
        guard let viewModel else { return }
        let openSource = telemetryOpenSource(for: viewModel.openReason)
        let contentRoute = telemetryContentRoute(for: viewModel.contentType)
        let presentation = telemetryPresentationMode(viewModel: viewModel)
        Task {
            await TelemetryService.shared.recordIslandClosed(
                openSource: openSource, contentRoute: contentRoute, presentation: presentation
            )
        }
    }

    private func telemetryPresentationMode(viewModel: NotchViewModel) -> String {
        switch viewModel.presentationMode {
        case .docked: return "docked"
        case .detached: return "detached"
        }
    }

    private func telemetryOpenSource(for reason: NotchOpenReason) -> String {
        switch reason {
        case .click: return "click"
        case .notification: return "notification"
        case .boot: return "boot"
        case .unknown: return "unknown"
        }
    }

    private func telemetryContentRoute(for contentType: NotchContentType) -> String {
        if activeCompletionNotification != nil { return "completion_notification" }
        switch contentType {
        case .instances: return "session_list"
        }
    }

    // MARK: - Startup

    private func primeStartupPresentationState(_ instances: [SessionState]) {
        // Single pass: build both sets at once
        var pendingIds = Set<String>()
        var waitingIds = Set<String>()
        for session in instances {
            if session.needsAttention { pendingIds.insert(session.stableId) }
            if session.phase == .waitingForInput { waitingIds.insert(session.stableId) }
        }
        previousPendingIds = pendingIds
        previousWaitingForInputIds = waitingIds
        _ = manualAttentionTracker.consumeNewAttentionSession(from: instances)
        primeCompletionNotificationTracking(instances)
    }

    private func primeCompletionNotificationTracking(_ instances: [SessionState]) {
        let sessionsById = Dictionary(uniqueKeysWithValues: instances.map { ($0.stableId, $0) })
        previousCompletionNotificationPhases = Dictionary(
            uniqueKeysWithValues: instances.map { ($0.stableId, $0.phase) }
        )
        synchronizeCompletionNotifications(with: sessionsById)
    }

    // MARK: - Computed Helpers (used by both Coordinator and View)

    func hasManualAttentionIndicator(sessionMonitor: SessionMonitor) -> Bool {
        sessionMonitor.instances.contains {
            $0.needsApprovalResponse || $0.intervention != nil
        }
    }

    func shouldHideForIdleState(viewModel: NotchViewModel, sessionMonitor: SessionMonitor, settings: AppSettingsStore) -> Bool {
        // Single pass over instances instead of 4 separate iterations
        var hasActive = false
        var hasPendingPermission = false
        var hasHumanIntervention = false
        for session in sessionMonitor.instances {
            if session.phase.isActive { hasActive = true }
            if session.needsApprovalResponse { hasPendingPermission = true }
            if session.phase == .waitingForInput && session.intervention != nil { hasHumanIntervention = true }
            if hasActive && hasPendingPermission && hasHumanIntervention { break }
        }
        let hasCompleted = hasCompletedReadyState(sessionMonitor: sessionMonitor)

        return settings.autoHideWhenIdle
            && !hasActive
            && !hasPendingPermission
            && !hasHumanIntervention
            && !hasCompleted
            && activeCompletionNotification == nil
    }

    func hasCompletedReadyState(sessionMonitor: SessionMonitor) -> Bool {
        let now = Date()
        return sessionMonitor.instances.contains { session in
            guard SessionCompletionStateEvaluator.isCompletedReadySession(session) else { return false }
            if let enteredAt = waitingForInputTimestamps[session.stableId] {
                return now.timeIntervalSince(enteredAt) < Self.completionDisplayDuration
            }
            return false
        }
    }

    func shouldHideClosedContent(viewModel: NotchViewModel, sessionMonitor: SessionMonitor?) -> Bool {
        guard let sessionMonitor else { return true }
        let hasActive = sessionMonitor.instances.contains { $0.phase.isActive }
        let hasAttention = sessionMonitor.instances.contains { $0.needsAttention }
        return !hasActive && !hasAttention && !isShowingDetachmentHint
    }

    func areReminderNotificationsSuppressed(settings: AppSettingsStore) -> Bool {
        settings.areNotificationsMutedTemporarily
    }

    // MARK: - Actions (called from View)

    func activateTemporaryReminderMute(viewModel: NotchViewModel, settings: AppSettingsStore) {
        if areReminderNotificationsSuppressed(settings: settings) {
            AppSettings.clearReminderNotificationMute()
        } else {
            AppSettings.muteReminderNotifications(for: Self.temporaryReminderMuteDuration)
            clearCompletionNotifications(keepPanelOpen: true)
            if viewModel.openReason == .notification {
                viewModel.presentSessionList(reason: .notification, sessionInstances: sessionMonitor?.instances ?? [])
            }
        }
    }

    func openSettingsWindow() {
        UpdateManager.shared.markUpdateSeen()
        SettingsWindowController.shared.present()
    }
}
