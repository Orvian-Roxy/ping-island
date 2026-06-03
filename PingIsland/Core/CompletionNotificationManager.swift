import Combine
import Foundation
import SwiftUI

/// Manages the completion notification queue for the notch view.
/// Handles enqueueing, presenting, dismissing, and synchronizing notifications.
@MainActor
final class CompletionNotificationManager: ObservableObject {
    @Published private(set) var activeNotification: SessionCompletionNotification?
    @Published private(set) var queue: [SessionCompletionNotification] = []

    private var previousPhases: [String: SessionPhase] = [:]

    // MARK: - Public Interface

    var hasActiveNotification: Bool { activeNotification != nil }
    var hasQueuedNotifications: Bool { !queue.isEmpty }

    func synchronize(with instances: [SessionState]) {
        let sessionsById = Dictionary(uniqueKeysWithValues: instances.map { ($0.stableId, $0) })

        if let active = activeNotification {
            if let latest = sessionsById[active.session.stableId] {
                activeNotification?.session = latest
            } else {
                dismissActive(closePanel: false, advanceQueue: true, onCloseNotch: {})
            }
        }

        queue = queue.compactMap { notification in
            guard let latest = sessionsById[notification.session.stableId] else { return nil }
            var updated = notification
            updated.session = latest
            return updated
        }
    }

    func handleStateChange(
        instances: [SessionState],
        notificationsSuppressed: Bool,
        notchOpened: Bool,
        contentTypeIsInstances: Bool,
        hasPendingPermission: Bool,
        hasHumanIntervention: Bool,
        shouldSuppressAutomaticPresentation: Bool,
        openReason: NotchOpenReason?,
        autoOpenCompletionPanel: Bool,
        autoOpenCompactedPanel: Bool,
        onOpenForNotification: () -> Void,
        onCloseNotch: () -> Void
    ) {
        synchronize(with: instances)

        if notificationsSuppressed {
            if activeNotification != nil || !queue.isEmpty {
                clear(keepPanelOpen: true, onCloseNotch: onCloseNotch)
            }
            previousPhases = Dictionary(
                uniqueKeysWithValues: instances.map { ($0.stableId, $0.phase) }
            )
            return
        }

        let currentPhases = Dictionary(
            uniqueKeysWithValues: instances.map { ($0.stableId, $0.phase) }
        )

        if notchOpened && activeNotification == nil {
            previousPhases = currentPhases
            queue.removeAll()
            return
        }

        let newNotifications = instances
            .compactMap { session -> SessionCompletionNotification? in
                let previousPhase = self.previousPhases[session.stableId]

                if SessionCompletionNotificationPolicy.shouldQueueCompactedNotification(
                    for: session, previousPhase: previousPhase, isEnabled: autoOpenCompactedPanel
                ) {
                    return SessionCompletionNotification(session: session, kind: .compacted)
                }
                if SessionCompletionNotificationPolicy.shouldQueueCompletedNotification(
                    for: session, previousPhase: previousPhase, isEnabled: autoOpenCompletionPanel
                ) {
                    return SessionCompletionNotification(session: session, kind: .completed)
                }
                if SessionCompletionNotificationPolicy.shouldQueueEndedNotification(
                    for: session, previousPhase: previousPhase, isEnabled: autoOpenCompletionPanel
                ) {
                    return SessionCompletionNotification(session: session, kind: .ended)
                }
                return nil
            }
            .sorted { $0.session.lastActivity < $1.session.lastActivity }

        for notification in newNotifications {
            enqueue(notification)
        }

        previousPhases = currentPhases
        presentNextIfNeeded(
            notificationsSuppressed: notificationsSuppressed,
            hasPendingPermission: hasPendingPermission,
            hasHumanIntervention: hasHumanIntervention,
            shouldSuppressAutomaticPresentation: shouldSuppressAutomaticPresentation,
            contentTypeIsInstances: contentTypeIsInstances,
            notchOpened: notchOpened,
            openReason: openReason,
            onOpenForNotification: onOpenForNotification
        )
    }

    func clear(keepPanelOpen: Bool, onCloseNotch: () -> Void) {
        remove(matching: { _ in true }, keepPanelOpen: keepPanelOpen, onCloseNotch: onCloseNotch)
    }

    func remove(
        matching shouldRemove: (SessionCompletionNotification.Kind) -> Bool,
        keepPanelOpen: Bool,
        onCloseNotch: () -> Void
    ) {
        queue.removeAll { shouldRemove($0.kind) }

        if let active = activeNotification, shouldRemove(active.kind) {
            dismissActive(closePanel: !keepPanelOpen, advanceQueue: true, onCloseNotch: onCloseNotch)
        }
    }

    func dismissActive(closePanel: Bool, advanceQueue: Bool, onCloseNotch: () -> Void) {
        guard activeNotification != nil else {
            if advanceQueue {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.presentNextIfNeeded(
                        notificationsSuppressed: false,
                        hasPendingPermission: false,
                        hasHumanIntervention: false,
                        shouldSuppressAutomaticPresentation: false,
                        contentTypeIsInstances: true,
                        notchOpened: false,
                        openReason: nil,
                        onOpenForNotification: {}
                    )
                }
            }
            return
        }

        activeNotification = nil

        if closePanel {
            onCloseNotch()
        }

        if advanceQueue {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.presentNextIfNeeded(
                    notificationsSuppressed: false,
                    hasPendingPermission: false,
                    hasHumanIntervention: false,
                    shouldSuppressAutomaticPresentation: false,
                    contentTypeIsInstances: true,
                    notchOpened: false,
                    openReason: nil,
                    onOpenForNotification: {}
                )
            }
        }
    }

    // MARK: - Private

    private func enqueue(_ notification: SessionCompletionNotification) {
        if let active = activeNotification,
           active.session.stableId == notification.session.stableId {
            activeNotification?.session = notification.session
            return
        }

        if let index = queue.firstIndex(where: { $0.session.stableId == notification.session.stableId }) {
            var updated = queue[index]
            updated.session = notification.session
            queue[index] = updated
            return
        }

        queue.append(notification)
    }

    private func presentNextIfNeeded(
        notificationsSuppressed: Bool,
        hasPendingPermission: Bool,
        hasHumanIntervention: Bool,
        shouldSuppressAutomaticPresentation: Bool,
        contentTypeIsInstances: Bool,
        notchOpened: Bool,
        openReason: NotchOpenReason?,
        onOpenForNotification: () -> Void
    ) {
        guard !notificationsSuppressed else { return }
        guard activeNotification == nil else { return }
        guard !queue.isEmpty else { return }
        guard !shouldSuppressAutomaticPresentation else { return }
        guard !hasPendingPermission && !hasHumanIntervention else { return }
        guard contentTypeIsInstances else { return }

        if notchOpened && openReason != .notification {
            return
        }

        let next = queue.removeFirst()
        activeNotification = next

        if !notchOpened || openReason != .notification {
            onOpenForNotification()
        }
    }
}
