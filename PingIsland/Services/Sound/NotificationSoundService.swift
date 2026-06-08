//
//  NotificationSoundService.swift
//  PingIsland
//
//  Centralized sound triggering based on hook events.
//  Replaces the duplicated delta-detection logic in NotchView
//  and DetachedIslandWindowController.
//

import Foundation
import os.log

@MainActor
final class NotificationSoundService {
    static let shared = NotificationSoundService()

    private let logger = AppLogger.logger(category: "SoundService")
    private let debounceInterval: TimeInterval = 2.0
    private var lastSoundPlayTime: Date = .distantPast

    private init() {}

    // MARK: - Public API

    /// Evaluate whether a sound should play for the given hook event and session state.
    /// Call this after the session state has been fully updated.
    func evaluateAndPlaySound(event: HookEvent, session: SessionState) async {
        guard AppSettings.soundEnabled else { return }

        guard let soundEvent = soundEvent(for: event, session: session) else { return }

        guard await shouldPlayNotificationSound(session: session) else { return }

        let now = Date()
        guard now.timeIntervalSince(lastSoundPlayTime) >= debounceInterval else {
            logger.debug("Sound debounced for event=\(event.event, privacy: .public)")
            return
        }
        lastSoundPlayTime = now

        AppSettings.playSound(for: soundEvent)
    }

    /// Evaluate whether a taskCompleted sound should play when a session
    /// transitions from a non-waitingForInput phase to waitingForInput.
    /// Call this after the session state has been fully updated.
    func evaluateTaskCompletionSound(
        session: SessionState,
        previousPhase: SessionPhase?
    ) async {
        guard AppSettings.soundEnabled else { return }
        guard previousPhase != .waitingForInput else { return }
        guard session.phase == .waitingForInput else { return }
        guard session.intervention == nil else { return }
        guard SessionCompletionStateEvaluator.hasCompletedAssistantReply(for: session) else { return }

        guard await shouldPlayNotificationSound(session: session) else { return }

        let now = Date()
        guard now.timeIntervalSince(lastSoundPlayTime) >= debounceInterval else {
            logger.debug("Task completion sound debounced")
            return
        }
        lastSoundPlayTime = now

        AppSettings.playSound(for: .taskCompleted)
    }

    /// Evaluate whether a taskError sound should play when a tool completes with error.
    func evaluateToolErrorSound(session: SessionState) async {
        guard AppSettings.soundEnabled else { return }

        guard await shouldPlayNotificationSound(session: session) else { return }

        let now = Date()
        guard now.timeIntervalSince(lastSoundPlayTime) >= debounceInterval else {
            logger.debug("Tool error sound debounced")
            return
        }
        lastSoundPlayTime = now

        AppSettings.playSound(for: .taskError)
    }

    // MARK: - Event-Based Sound Mapping

    private func soundEvent(for event: HookEvent, session: SessionState) -> NotificationEvent? {
        switch event.event {
        case "UserPromptSubmit":
            return .processingStarted

        case "Notification":
            return notificationSoundEvent(event: event, session: session)

        case "PermissionRequest":
            return attentionSoundIfApplicable(session: session)

        case "PreCompact":
            return .resourceLimit

        default:
            if event.status == "compacting" {
                return .resourceLimit
            }
            return nil
        }
    }

    private func notificationSoundEvent(event: HookEvent, session: SessionState) -> NotificationEvent? {
        if event.notificationType == "permission_prompt" {
            return attentionSoundIfApplicable(session: session)
        }

        if session.intervention != nil && session.phase == .waitingForInput {
            return attentionSoundIfApplicable(session: session)
        }

        return nil
    }

    private func attentionSoundIfApplicable(session: SessionState) -> NotificationEvent? {
        guard !session.autoApprovePermissions else { return nil }
        if session.provider == .codex,
           CodexAppServerMonitor.isGuardianAutoApprove(threadId: session.sessionId) {
            return nil
        }
        guard session.needsApprovalResponse
            || (session.phase == .waitingForInput && session.intervention != nil) else {
            return nil
        }
        return .attentionRequired
    }

    // MARK: - Focus Check

    private func shouldPlayNotificationSound(session: SessionState) async -> Bool {
        guard let pid = session.pid else {
            return true
        }
        let isFocused = await TerminalVisibilityDetector.isSessionFocused(sessionPid: pid)
        return !isFocused
    }
}
