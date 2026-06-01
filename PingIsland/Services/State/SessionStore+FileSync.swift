import Foundation
import os.log

extension SessionStore {

    // MARK: - Qoder Conversation Poll

    private static let qoderPollKind = "qoder-poll"

    func updateQoderConversationPoll(for session: SessionState, event: HookEvent) {
        guard session.clientInfo.brand == .qoder else {
            cancelSessionTask(key: sessionTaskKey(Self.qoderPollKind, session.sessionId))
            return
        }

        if session.phase == .ended || event.event == "Stop" || event.status == "ended" {
            cancelSessionTask(key: sessionTaskKey(Self.qoderPollKind, session.sessionId))
            return
        }

        guard event.event == "UserPromptSubmit" else { return }
        scheduleQoderConversationPoll(sessionId: session.sessionId)
    }

    func scheduleQoderConversationPoll(sessionId: String) {
        schedulePollingTask(
            key: sessionTaskKey(Self.qoderPollKind, sessionId),
            activeIntervalNs: qoderConversationPollIntervalNs,
            quietIntervalNs: qoderConversationQuietPollIntervalNs,
            timeoutNs: qoderConversationPollTimeoutNs,
            shouldContinue: { [weak self] in
                guard let session = await self?.session(for: sessionId) else { return false }
                return session.clientInfo.brand == .qoder && session.phase != .ended
            },
            refresh: { [weak self] in
                await self?.refreshQoderFallbackState(sessionId: sessionId)
                return false
            }
        )
    }

    func refreshQoderFallbackState(sessionId: String) async {
        guard var session = sessions[sessionId], session.clientInfo.brand == .qoder else { return }

        let previousPhase = session.phase
        let previousIntervention = session.intervention
        await applyQoderFallbackIntervention(to: &session)

        guard session.phase != previousPhase || session.intervention != previousIntervention else {
            return
        }

        sessions[sessionId] = session
        publishState()
    }

    // MARK: - CodeBuddy CLI Question Poll

    private static let codeBuddyPollKind = "codebuddy-poll"

    func updateCodeBuddyCLIQuestionPoll(for session: SessionState, event: HookEvent) {
        guard isCodeBuddyCLIAskUserQuestionNotification(event, session: session) else {
            if session.clientInfo.isCodeBuddyCLIClient, session.phase == .ended {
                cancelSessionTask(key: sessionTaskKey(Self.codeBuddyPollKind, session.sessionId))
            }
            return
        }

        if session.intervention?.metadata["source"] == "codebuddy_cli_transcript" {
            cancelSessionTask(key: sessionTaskKey(Self.codeBuddyPollKind, session.sessionId))
            return
        }

        guard session.intervention?.metadata["source"] == "codebuddy_cli_notification" else {
            return
        }

        scheduleCodeBuddyCLIQuestionPoll(sessionId: session.sessionId)
    }

    func scheduleCodeBuddyCLIQuestionPoll(sessionId: String) {
        schedulePollingTask(
            key: sessionTaskKey(Self.codeBuddyPollKind, sessionId),
            activeIntervalNs: codeBuddyCLIQuestionPollIntervalNs,
            quietIntervalNs: codeBuddyCLIQuestionQuietPollIntervalNs,
            timeoutNs: codeBuddyCLIQuestionPollTimeoutNs,
            shouldContinue: { [weak self] in
                guard let session = await self?.session(for: sessionId) else { return false }
                return session.clientInfo.isCodeBuddyCLIClient && session.phase != .ended
            },
            refresh: { [weak self] in
                guard let self else { return true }
                return await self.refreshCodeBuddyCLIQuestionIntervention(sessionId: sessionId)
            }
        )
    }

    func refreshCodeBuddyCLIQuestionIntervention(sessionId: String) async -> Bool {
        guard var session = sessions[sessionId],
              session.intervention?.metadata["source"] == "codebuddy_cli_notification" else {
            return true
        }

        guard let intervention = await parseCodeBuddyCLIQuestionIntervention(
            sessionId: session.sessionId,
            cwd: session.cwd,
            explicitFilePath: session.clientInfo.sessionFilePath,
            actorClientInfo: session.clientInfo,
            provider: session.provider,
            responseToolUseId: session.intervention?.id
        ) else {
            return false
        }

        session.intervention = intervention
        session.phase = .waitingForInput
        session.lastActivity = Date()
        sessions[sessionId] = session
        publishState()
        return true
    }

    // MARK: - Energy-Aware Poll Interval

    func supplementalPollInterval(activeIntervalNs: UInt64, quietIntervalNs: UInt64) async -> UInt64? {
        let energyState = await MainActor.run {
            let policy = EnergyGovernor.shared.policy
            return (
                allowsFileWatcherRetry: policy.allowsFileWatcherRetry,
                usesFullCadence: policy.animationLevel == .full
            )
        }
        guard energyState.allowsFileWatcherRetry else { return nil }
        return energyState.usesFullCadence ? activeIntervalNs : quietIntervalNs
    }

}
