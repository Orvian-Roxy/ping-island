import Foundation
import os.log

extension SessionStore {

    // MARK: - File Sync Scheduling

    func scheduleFileSync(sessionId: String, cwd: String, explicitFilePath: String? = nil) {
        // Cancel existing sync
        cancelPendingSync(sessionId: sessionId)

        // Schedule new debounced sync
        pendingSyncs[sessionId] = Task { [weak self, syncDebounceNs] in
            try? await Task.sleep(nanoseconds: syncDebounceNs)
            guard !Task.isCancelled else { return }

            // Parse incrementally for tool tracking and conversation info
            let result = await ConversationParser.shared.parseIncremental(
                sessionId: sessionId,
                cwd: cwd,
                explicitFilePath: explicitFilePath
            )

            if result.clearDetected {
                await self?.process(.clearDetected(sessionId: sessionId))
            }

            let hasPendingCompletedToolResult = await self?.hasPendingCompletedToolResult(
                sessionId: sessionId,
                completedToolIds: result.completedToolIds
            ) ?? false

            let payload = FileUpdatePayload(
                sessionId: sessionId,
                cwd: cwd,
                completedToolIds: result.completedToolIds,
                clearDetected: result.clearDetected,
                conversationInfo: result.conversationInfo
            )

            await self?.process(.fileUpdated(payload))
        }
    }

    func hasPendingCompletedToolResult(sessionId: String, completedToolIds: Set<String>) -> Bool {
        guard !completedToolIds.isEmpty,
              let session = sessions[sessionId] else {
            return false
        }

        if let intervention = session.intervention,
           completedToolIds.contains(where: { intervention.matchesResolvedToolUseId($0) }) {
            return true
        }

        return session.chatItems.contains { item in
            guard completedToolIds.contains(item.id),
                  case .toolCall(let tool) = item.type else {
                return false
            }
            return tool.status == .running || tool.status == .waitingForApproval
        }
    }

    func cancelPendingSync(sessionId: String) {
        pendingSyncs[sessionId]?.cancel()
        pendingSyncs.removeValue(forKey: sessionId)
    }

    func updateQoderConversationPoll(for session: SessionState, event: HookEvent) {
        guard session.clientInfo.brand == .qoder else {
            cancelPendingQoderConversationPoll(sessionId: session.sessionId)
            return
        }

        if session.phase == .ended || event.event == "Stop" || event.status == "ended" {
            cancelPendingQoderConversationPoll(sessionId: session.sessionId)
            return
        }

        guard event.event == "UserPromptSubmit" else { return }
        scheduleQoderConversationPoll(sessionId: session.sessionId)
    }

    func scheduleQoderConversationPoll(sessionId: String) {
        cancelPendingQoderConversationPoll(sessionId: sessionId)

        let pollID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }

            let startedAt = Date()
            while !Task.isCancelled {
                guard let session = await self.session(for: sessionId),
                      session.clientInfo.brand == .qoder,
                      session.phase != .ended else {
                    break
                }

                await self.refreshQoderFallbackState(sessionId: sessionId)

                if Date().timeIntervalSince(startedAt) * 1_000_000_000 >= Double(self.qoderConversationPollTimeoutNs) {
                    break
                }

                guard let pollIntervalNs = await self.supplementalPollInterval(
                    activeIntervalNs: self.qoderConversationPollIntervalNs,
                    quietIntervalNs: self.qoderConversationQuietPollIntervalNs
                ) else {
                    break
                }

                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }

            await self.finishQoderConversationPoll(sessionId: sessionId, pollID: pollID)
        }

        pendingQoderConversationPolls[sessionId] = (id: pollID, task: task)
    }

    func cancelPendingQoderConversationPoll(sessionId: String) {
        pendingQoderConversationPolls[sessionId]?.task.cancel()
        pendingQoderConversationPolls.removeValue(forKey: sessionId)
    }

    func finishQoderConversationPoll(sessionId: String, pollID: UUID) {
        guard pendingQoderConversationPolls[sessionId]?.id == pollID else { return }
        pendingQoderConversationPolls.removeValue(forKey: sessionId)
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

    func updateOpenClawConversationPoll(for session: SessionState, event: HookEvent) {
        guard session.clientInfo.isOpenClawGatewayClient else {
            cancelPendingOpenClawConversationPoll(sessionId: session.sessionId)
            return
        }

        if session.phase == .ended || event.status == "ended" {
            cancelPendingOpenClawConversationPoll(sessionId: session.sessionId)
            return
        }

        guard event.event.hasPrefix("message:") else { return }
        scheduleOpenClawConversationPoll(sessionId: session.sessionId)
    }

    func scheduleOpenClawConversationPoll(sessionId: String) {
        cancelPendingOpenClawConversationPoll(sessionId: sessionId)

        let pollID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }

            let startedAt = Date()
            while !Task.isCancelled {
                guard let session = await self.session(for: sessionId),
                      session.clientInfo.isOpenClawGatewayClient,
                      session.phase != .ended else {
                    break
                }

                await self.scheduleOpenClawConversationSync(
                    sessionId: sessionId,
                    cwd: session.cwd,
                    explicitFilePath: session.clientInfo.sessionFilePath
                )

                if Date().timeIntervalSince(startedAt) * 1_000_000_000 >= Double(self.openClawConversationPollTimeoutNs) {
                    break
                }

                guard let pollIntervalNs = await self.supplementalPollInterval(
                    activeIntervalNs: self.openClawConversationPollIntervalNs,
                    quietIntervalNs: self.openClawConversationQuietPollIntervalNs
                ) else {
                    break
                }

                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }

            await self.finishOpenClawConversationPoll(sessionId: sessionId, pollID: pollID)
        }

        pendingOpenClawConversationPolls[sessionId] = (id: pollID, task: task)
    }

    func scheduleOpenClawConversationSync(
        sessionId: String,
        cwd: String,
        explicitFilePath: String?
    ) {
        scheduleFileSync(
            sessionId: sessionId,
            cwd: cwd,
            explicitFilePath: explicitFilePath
        )
    }

    func cancelPendingOpenClawConversationPoll(sessionId: String) {
        pendingOpenClawConversationPolls[sessionId]?.task.cancel()
        pendingOpenClawConversationPolls.removeValue(forKey: sessionId)
    }

    func finishOpenClawConversationPoll(sessionId: String, pollID: UUID) {
        guard pendingOpenClawConversationPolls[sessionId]?.id == pollID else { return }
        pendingOpenClawConversationPolls.removeValue(forKey: sessionId)
    }

    func updateCodeBuddyCLIQuestionPoll(for session: SessionState, event: HookEvent) {
        guard isCodeBuddyCLIAskUserQuestionNotification(event, session: session) else {
            if session.clientInfo.isCodeBuddyCLIClient, session.phase == .ended {
                cancelPendingCodeBuddyCLIQuestionPoll(sessionId: session.sessionId)
            }
            return
        }

        if session.intervention?.metadata["source"] == "codebuddy_cli_transcript" {
            cancelPendingCodeBuddyCLIQuestionPoll(sessionId: session.sessionId)
            return
        }

        guard session.intervention?.metadata["source"] == "codebuddy_cli_notification" else {
            return
        }

        scheduleCodeBuddyCLIQuestionPoll(sessionId: session.sessionId)
    }

    func scheduleCodeBuddyCLIQuestionPoll(sessionId: String) {
        cancelPendingCodeBuddyCLIQuestionPoll(sessionId: sessionId)

        let pollID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }

            let startedAt = Date()
            while !Task.isCancelled {
                guard let session = await self.session(for: sessionId),
                      session.clientInfo.isCodeBuddyCLIClient,
                      session.phase != .ended else {
                    break
                }

                if await self.refreshCodeBuddyCLIQuestionIntervention(sessionId: sessionId) {
                    break
                }

                if Date().timeIntervalSince(startedAt) * 1_000_000_000 >= Double(self.codeBuddyCLIQuestionPollTimeoutNs) {
                    break
                }

                guard let pollIntervalNs = await self.supplementalPollInterval(
                    activeIntervalNs: self.codeBuddyCLIQuestionPollIntervalNs,
                    quietIntervalNs: self.codeBuddyCLIQuestionQuietPollIntervalNs
                ) else {
                    break
                }

                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }

            await self.finishCodeBuddyCLIQuestionPoll(sessionId: sessionId, pollID: pollID)
        }

        pendingCodeBuddyCLIQuestionPolls[sessionId] = (id: pollID, task: task)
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

    func cancelPendingCodeBuddyCLIQuestionPoll(sessionId: String) {
        pendingCodeBuddyCLIQuestionPolls[sessionId]?.task.cancel()
        pendingCodeBuddyCLIQuestionPolls.removeValue(forKey: sessionId)
    }

    func finishCodeBuddyCLIQuestionPoll(sessionId: String, pollID: UUID) {
        guard pendingCodeBuddyCLIQuestionPolls[sessionId]?.id == pollID else { return }
        pendingCodeBuddyCLIQuestionPolls.removeValue(forKey: sessionId)
    }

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

    func scheduleCodexRolloutSync(
        sessionId: String,
        clientInfo: SessionClientInfo,
        cwd: String
    ) {
        cancelPendingSync(sessionId: sessionId)

        pendingSyncs[sessionId] = Task { [weak self, syncDebounceNs] in
            try? await Task.sleep(nanoseconds: syncDebounceNs)
            guard !Task.isCancelled else { return }

            let appServerSnapshot: CodexThreadSnapshot?
            do {
                appServerSnapshot = try await CodexAppServerMonitor.shared.readThread(
                    threadId: sessionId,
                    includeTurns: true
                )
            } catch {
                appServerSnapshot = nil
                // Fall back to rollout parsing when the app-server is unavailable
                // or the thread hasn't been materialized there yet.
            }

            guard let snapshot = await CodexRolloutParser.shared.parseThread(
                threadId: sessionId,
                fallbackCwd: cwd,
                clientInfo: clientInfo
            ) else {
                return
            }

            if let appServerSnapshot,
               snapshot.intervention == nil,
               snapshot.historyItems.count <= appServerSnapshot.historyItems.count,
               snapshot.updatedAt <= appServerSnapshot.updatedAt {
                return
            }

            await self?.syncCodexThreadSnapshot(snapshot, ingress: .hookBridge)
        }
    }

}
