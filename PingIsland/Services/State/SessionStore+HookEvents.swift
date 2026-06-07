import Foundation
import os.log

extension SessionStore {

    // MARK: - Hook Event Processing

    private func getCachedProcessTree() async -> [Int: ProcessInfo] {
        if let cached = cachedProcessTree,
           Date().timeIntervalSince(cached.timestamp) < processTreeCacheTTL {
            return cached.tree
        }
        let tree = await Task.detached {
            ProcessTreeBuilder.shared.buildTree()
        }.value
        cachedProcessTree = (tree: tree, timestamp: Date())
        return tree
    }

    func processNativeRuntimeSessionStarted(_ handle: SessionRuntimeHandle) {
        let projectName = Self.projectName(for: handle.cwd, fallback: handle.provider.displayName)

        let runtimeClientInfo: SessionClientInfo
        switch handle.provider {
        case .claude:
            runtimeClientInfo = SessionClientInfo(
                kind: .claudeCode,
                name: "Claude Native",
                origin: "native-runtime",
                sessionFilePath: handle.sessionFilePath,
                processName: "claude"
            )
        case .codex:
            runtimeClientInfo = SessionClientInfo(
                kind: .codexCLI,
                name: "Codex Native",
                origin: "native-runtime",
                sessionFilePath: handle.sessionFilePath,
                processName: "codex"
            )
        case .kimi:
            runtimeClientInfo = SessionClientInfo(
                kind: .custom,
                profileID: "kimi",
                name: "Kimi Native",
                origin: "native-runtime",
                sessionFilePath: handle.sessionFilePath,
                processName: "kimi"
            )
        case .gemini:
            runtimeClientInfo = SessionClientInfo(
                kind: .custom,
                profileID: "gemini",
                name: "Gemini Native",
                origin: "native-runtime",
                sessionFilePath: handle.sessionFilePath,
                processName: "gemini"
            )
        case .copilot:
            runtimeClientInfo = SessionClientInfo.default(for: .copilot)
        }

        let resolvedClientInfo = normalizedClientInfo(
            runtimeClientInfo.merged(with: runtimeClientInfo),
            provider: handle.provider,
            sessionId: handle.sessionID
        )

        let existing = sessions[handle.sessionID]
        let session = SessionState(
            sessionId: handle.sessionID,
            cwd: handle.cwd,
            projectName: projectName,
            provider: handle.provider,
            clientInfo: resolvedClientInfo,
            ingress: .nativeRuntime,
            sessionName: existing?.sessionName,
            pid: existing?.pid,
            tty: existing?.tty,
            isInTmux: existing?.isInTmux ?? false,
            autoApprovePermissions: existing?.autoApprovePermissions ?? false,
            phase: existing?.phase == .ended ? .idle : (existing?.phase ?? .idle),
            chatItems: existing?.chatItems ?? [],
            toolTracker: existing?.toolTracker ?? ToolTracker(),
            completedErrorToolIDs: existing?.completedErrorToolIDs ?? [],
            subagentState: existing?.subagentState ?? SubagentState(),
            firstUserPrompt: existing?.firstUserPrompt,
            latestUserMessage: existing?.latestUserMessage,
            latestOutput: existing?.latestOutput,
            latestOutputRole: existing?.latestOutputRole,
            needsClearReconciliation: existing?.needsClearReconciliation ?? false,
            lastActivity: Date(),
            createdAt: existing?.createdAt ?? handle.createdAt
        )

        sessions[handle.sessionID] = session
        Task {
            await TelemetryService.shared.recordSessionDetected(session)
        }
    }

    func processDesktopTurnCompleted(sessionId: String) {
        guard var session = sessions[sessionId] else { return }
        let oldPhase = session.phase
        if session.phase.canTransition(to: .waitingForInput) {
            session.phase = .waitingForInput
            sessions[sessionId] = session
            Self.logger.info(
                "Desktop turn completed session=\(sessionId.prefix(8), privacy: .public) phase=\(oldPhase.description, privacy: .public)→waitingForInput"
            )
            Task {
                await NotificationSoundService.shared.evaluateTaskCompletionSound(
                    session: session,
                    previousPhase: oldPhase
                )
            }
        }
    }

    func processHookEvent(_ event: HookEvent) async {
        if shouldDropIgnoredCodexAuxiliaryHookEvent(event) {
            return
        }
        if shouldIgnoreCodexHookEvent(event, existingSession: sessions[event.sessionId]) {
            ignoredCodexAuxiliaryHookSessionIds.insert(event.sessionId)
            clearCodexSessionAliases(for: event.sessionId)
            removeIgnoredCodexPlaceholderIfNeeded(sessionId: event.sessionId)
            Self.logger.notice(
                "Ignoring auxiliary Codex hook event session=\(event.sessionId.prefix(8), privacy: .public) event=\(event.event, privacy: .public)"
            )
            return
        }

        let sessionId = event.provider == .codex
            ? resolveOrAdoptCodexHookSession(event)
            : event.sessionId

        // When Codex fires a PermissionRequest hook with permission_mode=bypassPermissions,
        // Codex has already auto-approved the tool call internally (approval_mode "never").
        // No UI card is needed — respond to the hook immediately so the hook client is
        // never left waiting on a 24-hour timeout.
        //
        // All other PermissionRequest hooks (permission_mode=default etc.) represent
        // genuine approval requests where Codex is waiting for Island's response.
        // Fall through to show an approval card.
        if event.codexBypassPermissions {
            Self.logger.notice(
                "Suppressing bypassPermissions hook session=\(sessionId.prefix(8), privacy: .public)"
            )
            HookSocketServer.shared.respondToPermissionBySession(sessionId: sessionId, decision: "approve")
            return
        }

        if shouldIgnoreClaudeAskUserQuestionPermissionRequest(event) {
            Self.logger.notice(
                "Ignoring duplicate Claude AskUserQuestion permission session=\(sessionId, privacy: .public)"
            )
            return
        }
        var session = sessions[sessionId] ?? createSession(from: event)

        // Persist the session before await points so concurrent events (via actor
        // reentrancy) find it instead of creating a duplicate.  This avoids the
        // race where a Stop event runs during a Notification's await, ends its own
        // fresh copy, and then the Notification resumes against an already-ended
        // session.
        let isNewSession = sessions[sessionId] == nil
        if isNewSession {
            sessions[sessionId] = session
            endOrphanedSessions(sameProviderAs: session, newSessionId: sessionId)
            Task {
                await TelemetryService.shared.recordSessionDetected(session)
            }
        }

        let tree: [Int: ProcessInfo]
        if event.pid != nil || event.tty != nil {
            tree = await getCachedProcessTree()
        } else {
            tree = [:]
        }

        session.provider = event.provider
        session.clientInfo = session.clientInfo.merged(with: event.clientInfo)
        session.clientInfo = normalizedClientInfo(session.clientInfo, provider: event.provider, sessionId: sessionId)
        session.ingress = event.ingress
        applyHookWorkspace(event.cwd, to: &session)
        session.pid = event.pid
        if let pid = event.pid {
            session.isInTmux = ProcessTreeBuilder.shared.isInTmux(pid: pid, tree: tree)
        }
        if let tty = event.tty {
            session.tty = tty.replacingOccurrences(of: "/dev/", with: "")
        }
        if let runtimeClientInfo = await runtimeClientInfo(for: session, tree: tree) {
            session.clientInfo = session.clientInfo.merged(with: runtimeClientInfo)
            session.clientInfo = normalizedClientInfo(session.clientInfo, provider: event.provider, sessionId: sessionId)
        }
        await TerminalAutomationPermissionCoordinator.shared.prepareIfNeeded(
            provider: event.provider,
            clientInfo: session.clientInfo,
            sessionId: sessionId
        )
        if let enrichedGhosttyClientInfo = await enrichedGhosttyClientInfoIfNeeded(
            current: session.clientInfo,
            event: event,
            workspacePath: session.cwd
        ) {
            session.clientInfo = normalizedClientInfo(
                session.clientInfo.merged(with: enrichedGhosttyClientInfo),
                provider: event.provider,
                sessionId: sessionId
            )
        }

        // After the await points another event may have mutated the persisted
        // copy (actor reentrancy).  Merge the enriched client info into the
        // latest snapshot so we don't silently discard phase / chatItem changes
        // made by the concurrent event.
        if let latest = sessions[sessionId], latest.lastActivity > session.lastActivity {
            session = latest
            // Re-apply enrichment
            session.clientInfo = session.clientInfo.merged(with: event.clientInfo)
            session.clientInfo = normalizedClientInfo(session.clientInfo, provider: event.provider, sessionId: sessionId)
            applyHookWorkspace(event.cwd, to: &session)
        }

        let previousLastActivity = session.lastActivity
        if !(event.status == "ended" && session.phase == .ended) {
            session.lastActivity = Date()
        }
        if let hookMessage = Self.normalizedHookMessage(event.message) {
            if shouldCaptureHookMessage(hookMessage, for: event, session: session) {
                session.latestHookMessage = hookMessage
            }
            // Capture firstUserPrompt from hook events (no disk read needed)
            if session.firstUserPrompt == nil,
               event.event == "UserPromptSubmit",
               !hookMessage.isEmpty {
                session.firstUserPrompt = String(hookMessage.prefix(SessionState.Constants.maxFirstPromptLength))
            }
            // Update latestUserMessage and latestOutput from hook events
            if !hookMessage.isEmpty {
                if event.event == "UserPromptSubmit" {
                    session.latestUserMessage = String(hookMessage.prefix(SessionState.Constants.maxLatestMessageLength))
                } else if event.event == "PostToolUse" {
                    session.latestOutput = String(hookMessage.prefix(SessionState.Constants.maxLatestMessageLength))
                    session.latestOutputRole = "tool"
                } else if event.event == "Stop" {
                    session.latestOutput = String(hookMessage.prefix(SessionState.Constants.maxLatestMessageLength))
                    session.latestOutputRole = "assistant"
                }
            }
        }

        // For hook-only clients without JSONL (e.g. Hermes), build chat history
        // directly from hook events so users can see conversation content.
        if session.clientInfo.isHermesClient {
            appendHermesHookChatItem(event: event, session: &session)
        }

        if session.clientInfo.isGeminiClient {
            appendGeminiHookChatItem(event: event, session: &session)
        }

        // Kimi hooks don't carry message content, but Stop means the agent finished
        // its turn. Set lastMessageRole so completion notifications/sounds fire.
        if session.clientInfo.isKimiClient {
            processKimiHookCompletion(event: event, session: &session)
        }

        let shouldPreserveEndedStopForAnsweredQuestion =
            event.status == "ended"
            && event.event == "Stop"
            && session.intervention?.awaitsExternalContinuation == true
            && session.clientInfo.prefersAnsweredQuestionFollowupAction

        let previousPendingHookResponse = pendingHookResponse(in: session)
        let previousPhase = session.phase

        if event.status == "ended", !shouldPreserveEndedStopForAnsweredQuestion {
            markSessionEnded(&session)
            cancelOrphanedPendingHookResponse(
                previousPendingHookResponse,
                in: &session,
                reason: event.event
            )
            sessions[sessionId] = session
            syncLinkedQoderChildSessions(for: session)
            if session.clientInfo.isQwenCodeClient {
                Self.logger.info(
                    "Qwen session ended session=\(sessionId, privacy: .public) phase=\(session.phase.description, privacy: .public) notification=\((event.notificationType ?? "").prefix(40), privacy: .public) latestHook=\((session.latestHookMessage ?? "").prefix(120), privacy: .public) latestOutput=\((session.latestOutput ?? "").prefix(120), privacy: .public)"
                )
            }
            if session.clientInfo.isHermesClient {
                Self.logger.info(
                    "Hermes session ended session=\(sessionId, privacy: .public) phase=\(session.phase.description, privacy: .public) message=\((session.latestHookMessage ?? "").prefix(120), privacy: .public)"
                )
            }
            if session.clientInfo.isGeminiClient {
                Self.logger.info(
                    "Gemini session ended session=\(sessionId, privacy: .public) phase=\(session.phase.description, privacy: .public) message=\((session.latestHookMessage ?? "").prefix(120), privacy: .public)"
                )
            }
            cancelSessionTask(key: sessionTaskKey("codex-prune", sessionId))
            cancelSessionTask(key: sessionTaskKey("qoder-poll", sessionId))
            cancelSessionTask(key: sessionTaskKey("codebuddy-poll", sessionId))
            scheduleFinalSessionSync(for: session)
            Task {
                await TelemetryService.shared.recordSessionCompleted(session)
            }
            return
        }

        let codeBuddyCLINotificationIntervention = await codeBuddyCLINotificationQuestionIntervention(
            for: event,
            session: session
        )
        let newPhase: SessionPhase = shouldPreserveEndedStopForAnsweredQuestion || codeBuddyCLINotificationIntervention != nil
            ? .waitingForInput
            : event.determinePhase()
        let intervention = codeBuddyCLINotificationIntervention ?? event.intervention
        let preserveQwenQuestion = shouldPreserveQwenQuestionIntervention(
            for: event,
            newPhase: newPhase,
            currentIntervention: session.intervention
        )
        let preserveQoderCLIQuestion = shouldPreserveQoderCLIQuestionIntervention(
            for: event,
            currentIntervention: session.intervention
        )
        let preservedPendingApproval = preservedPendingApprovalContext(
            for: event,
            session: session,
            newPhase: newPhase
        )
        let shouldSuppressPendingApprovalCompletion = shouldSuppressPendingApprovalCompletion(
            for: event,
            session: session
        )
        let shouldClearCurrentIntervention = shouldClearIntervention(
            for: event,
            newPhase: newPhase,
            currentIntervention: session.intervention
        )
        let hasIncomingIntervention: Bool
        if case .some = intervention {
            hasIncomingIntervention = true
        } else {
            hasIncomingIntervention = false
        }
        let shouldPreserveActiveQuestionIntervention = session.intervention?.kind == .question
            && !hasIncomingIntervention
            && newPhase != .waitingForInput
            && !shouldClearCurrentIntervention

        if let preservedPendingApproval {
            Self.logger.debug(
                "Preserving waitingForApproval for \(sessionId.prefix(8), privacy: .public) on \(event.event, privacy: .public)"
            )
            session.phase = .waitingForApproval(preservedPendingApproval)
        } else if shouldPreserveActivePhaseDuringApparentIdle(
            session: session,
            incomingPhase: newPhase,
            referenceDate: Date(),
            previousLastActivity: previousLastActivity
        ) {
            session.lastActivity = previousLastActivity
        } else if let resumedPhase = resumedPhaseForFreshHookActivity(
            currentPhase: session.phase,
            incomingPhase: newPhase,
            event: event
        ) {
            session.phase = resumedPhase
        } else if shouldPreserveExistingQwenApprovalPhase(event: event, session: session, newPhase: newPhase) {
            Self.logger.debug(
                "Preserving existing Qwen approval phase over notification for \(sessionId.prefix(8), privacy: .public)"
            )
        } else if session.phase.canTransition(to: newPhase) {
            session.phase = newPhase
        } else {
            Self.logger.debug(
                "Invalid transition current=\(session.phase.description, privacy: .public) next=\(newPhase.description, privacy: .public), ignoring"
            )
        }

        if let intervention {
            if shouldQueuePendingQuestionIntervention(intervention, in: session) {
                enqueuePendingQuestionIntervention(intervention, in: &session)
            } else if session.clientInfo.brand == .qoder, intervention.kind == .question {
                session.intervention = mergedQoderQuestionIntervention(
                    current: session.intervention,
                    proposed: intervention
                )
            } else if shouldPreserveExistingQwenIntervention(
                for: event,
                currentIntervention: session.intervention
            ) {
                // Notification-derived approval should not override existing intervention
            } else if shouldPreserveInlineIntervention(
                current: session.intervention,
                proposed: intervention
            ) {
                // A parsed inline question should win over a fallback notification reminder.
            } else {
                session.intervention = intervention
            }

            if intervention.kind == .question {
                session.phase = .waitingForInput
            }
        } else if shouldPreserveActiveQuestionIntervention {
            session.phase = .waitingForInput
        } else if preserveQwenQuestion {
            session.phase = .waitingForInput
        } else if preserveQoderCLIQuestion {
            session.phase = .waitingForInput
        } else if shouldClearCurrentIntervention {
            clearCurrentIntervention(in: &session, nextPhase: session.phase)
        }

        if event.event == "PermissionRequest", let toolUseId = event.toolUseId {
            Self.logger.debug("Setting tool \(toolUseId.prefix(12), privacy: .public) status to waitingForApproval")
            updateToolStatus(in: &session, toolId: toolUseId, status: .waitingForApproval)
        }

        processToolTracking(
            event: event,
            session: &session,
            preservingPendingApproval: shouldSuppressPendingApprovalCompletion
        )
        processSubagentTracking(event: event, session: &session)

        if event.event == "Stop" {
            session.subagentState = SubagentState()
        }

        associateQoderChildSessionIfNeeded(sessionId: sessionId, event: event, session: &session)
        cancelOrphanedPendingHookResponse(
            previousPendingHookResponse,
            in: &session,
            reason: event.event
        )

        sessions[sessionId] = session
        await NotificationSoundService.shared.evaluateAndPlaySound(event: event, session: session)
        if event.event == "Stop" || event.status == "waiting_for_input" {
            await NotificationSoundService.shared.evaluateTaskCompletionSound(
                session: session,
                previousPhase: previousPhase
            )
        }
        syncLinkedQoderChildSessions(for: session)
        if session.clientInfo.isQwenCodeClient {
            Self.logger.info(
                "Qwen session updated session=\(sessionId, privacy: .public) event=\(event.event, privacy: .public) status=\(event.status, privacy: .public) notification=\((event.notificationType ?? "").prefix(40), privacy: .public) phase=\(session.phase.description, privacy: .public) latestHook=\((session.latestHookMessage ?? "").prefix(120), privacy: .public) latestOutput=\((session.latestOutput ?? "").prefix(120), privacy: .public)"
            )
        }
        if session.clientInfo.isHermesClient {
            Self.logger.info(
                "Hermes session updated session=\(sessionId, privacy: .public) event=\(event.event, privacy: .public) phase=\(session.phase.description, privacy: .public) message=\((session.latestHookMessage ?? "").prefix(120), privacy: .public)"
            )
        }
        updateCodexPlaceholderPrune(for: session)
        updateQoderConversationPoll(for: session, event: event)
        updateCodeBuddyCLIQuestionPoll(for: session, event: event)
    }

    nonisolated func shouldPreserveInlineIntervention(
        current: SessionIntervention?,
        proposed: SessionIntervention
    ) -> Bool {
        guard let current,
              current.supportsInlineResponse,
              proposed.metadata["source"] == "codebuddy_cli_notification",
              proposed.metadata["responseMode"] == "external_only" else {
            return false
        }

        return true
    }

    func codeBuddyCLINotificationQuestionIntervention(
        for event: HookEvent,
        session: SessionState
    ) async -> SessionIntervention? {
        guard isCodeBuddyCLIAskUserQuestionNotification(event, session: session) else {
            return nil
        }

        return await parseCodeBuddyCLIQuestionIntervention(for: event, session: session)
    }

    func parseCodeBuddyCLIQuestionIntervention(
        for event: HookEvent,
        session: SessionState
    ) async -> SessionIntervention? {
        let cwd = session.cwd.isEmpty ? event.cwd : session.cwd
        let explicitFilePath = event.clientInfo.sessionFilePath
            ?? session.clientInfo.sessionFilePath

        return await parseCodeBuddyCLIQuestionIntervention(
            sessionId: event.sessionId,
            cwd: cwd,
            explicitFilePath: explicitFilePath,
            actorClientInfo: event.clientInfo.isCodeBuddyCLIClient ? event.clientInfo : session.clientInfo,
            provider: event.provider,
            responseToolUseId: event.toolUseId
        )
    }

    func parseCodeBuddyCLIQuestionIntervention(
        sessionId: String,
        cwd: String,
        explicitFilePath: String?,
        actorClientInfo: SessionClientInfo,
        provider: SessionProvider,
        responseToolUseId: String?
    ) async -> SessionIntervention? {
        let actorName = actorClientInfo.interactionLabel(for: provider)

        return await ConversationParser.shared.pendingCodeBuddyCLIQuestionIntervention(
            sessionId: sessionId,
            cwd: cwd,
            explicitFilePath: explicitFilePath,
            actorName: actorName,
            responseToolUseId: responseToolUseId
        )
    }

    nonisolated func isCodeBuddyCLIAskUserQuestionNotification(
        _ event: HookEvent,
        session: SessionState
    ) -> Bool {
        event.provider == .claude
            && event.event == "Notification"
            && event.notificationType == "permission_prompt"
            && (event.clientInfo.isCodeBuddyCLIClient || session.clientInfo.isCodeBuddyCLIClient)
            && Self.isAskUserQuestionNotificationMessage(event.message)
    }

    nonisolated static func isAskUserQuestionNotificationMessage(_ message: String?) -> Bool {
        guard let normalizedMessage = message?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            return false
        }

        return normalizedMessage.contains("askuserquestion")
            || normalizedMessage.contains("ask user question")
            || normalizedMessage.contains("ask_user_question")
            || normalizedMessage.contains("askfollowupquestion")
            || normalizedMessage.contains("ask followup question")
            || normalizedMessage.contains("ask_followup_question")
    }

    func createSession(from event: HookEvent) -> SessionState {
        let resolvedCwd = event.cwd
        let projectName = Self.projectName(for: resolvedCwd, fallback: event.provider.displayName)
        let defaultClientInfo = SessionClientInfo.default(for: event.provider)
        let resolvedClientInfo = normalizedClientInfo(
            defaultClientInfo.merged(with: event.clientInfo),
            provider: event.provider,
            sessionId: event.sessionId
        )

        return SessionState(
            sessionId: event.sessionId,
            cwd: resolvedCwd,
            projectName: projectName,
            provider: event.provider,
            clientInfo: resolvedClientInfo,
            ingress: event.ingress,
            sessionName: nil,
            pid: event.pid,
            tty: event.tty?.replacingOccurrences(of: "/dev/", with: ""),
            isInTmux: false,  // Will be updated
            phase: .idle
        )
    }

    nonisolated func applyHookWorkspace(_ incomingCwd: String, to session: inout SessionState) {
        guard Self.shouldAdoptHookWorkspace(current: session.cwd, incoming: incomingCwd) else {
            return
        }

        let previousProjectName = session.projectName
        let previousCwd = session.cwd
        session.cwd = incomingCwd
        session.projectName = Self.projectName(for: incomingCwd, fallback: session.provider.displayName)
        if session.sessionName == previousProjectName
            || session.sessionName == Self.projectName(for: previousCwd, fallback: previousProjectName) {
            session.sessionName = nil
        }
    }

    func processToolTracking(event: HookEvent, session: inout SessionState) {
        processToolTracking(event: event, session: &session, preservingPendingApproval: false)
    }

    func shouldCaptureHookMessage(
        _ hookMessage: String,
        for event: HookEvent,
        session: SessionState
    ) -> Bool {
        guard event.clientInfo.isQwenCodeClient else { return true }

        // PermissionRequest messages: always skip to preserve earlier assistant messages
        if event.event == "PermissionRequest" {
            Self.logger.info(
                "Skipping Qwen PermissionRequest hook message session=\(event.sessionId, privacy: .public) incoming=\(hookMessage.prefix(120), privacy: .public) existing=\((session.latestHookMessage ?? "").prefix(120), privacy: .public)"
            )
            return false
        }

        // Notification permission_prompt: allow when creating a new approval state,
        // skip when there is already an active approval (PermissionRequest arrived first).
        if event.notificationType == "permission_prompt" {
            if session.phase.isWaitingForApproval {
                Self.logger.info(
                    "Skipping Qwen permission_prompt hook message (already in approval) session=\(event.sessionId, privacy: .public) incoming=\(hookMessage.prefix(120), privacy: .public)"
                )
                return false
            }
            return true
        }

        return true
    }

    /// Kimi Stop means the agent turn ended (assistant finished responding).
    /// Since Kimi hooks don't carry message text, we mark lastMessageRole as
    /// "assistant" implicitly so completion notifications and sounds work.
    func processKimiHookCompletion(event: HookEvent, session: inout SessionState) {
        guard event.event == "Stop" else { return }
        guard session.lastMessageRole != "assistant" else { return }
        session.latestOutputRole = "assistant"
    }

    /// Build chat history items from Hermes hook events so the conversation is
    /// visible in the session detail view even without a JSONL file.
    func appendHermesHookChatItem(event: HookEvent, session: inout SessionState) {
        switch event.event {
        case "UserPromptSubmit":
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update firstUserPrompt if not set
            if session.firstUserPrompt == nil {
                session.firstUserPrompt = String(message.prefix(SessionState.Constants.maxFirstPromptLength))
            }
            // Track latest user message independently
            session.latestUserMessage = String(message.prefix(SessionState.Constants.maxLatestMessageLength))
            Self.logger.debug(
                "Hermes hook processed type=user session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        case "Notification":
            guard event.notificationType == "assistant_message" else { return }
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update latestOutput from socket
            session.latestOutput = String(message.prefix(SessionState.Constants.maxLatestMessageLength))
            session.latestOutputRole = "assistant"
            Self.logger.debug(
                "Hermes hook processed type=assistant session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        default:
            break  // Tool events are handled by processToolTracking.
        }
    }

    /// Build chat history items from Gemini hook events so the conversation is
    /// visible in the session detail view even without a JSONL file.
    func appendGeminiHookChatItem(event: HookEvent, session: inout SessionState) {
        switch event.event {
        case "BeforeAgent", "BeforeToolSelection":
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update firstUserPrompt if not set
            if session.firstUserPrompt == nil {
                session.firstUserPrompt = String(message.prefix(SessionState.Constants.maxFirstPromptLength))
            }
            // Track latest user message independently
            session.latestUserMessage = String(message.prefix(SessionState.Constants.maxLatestMessageLength))
            Self.logger.debug(
                "Gemini hook processed type=user session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        case "AfterAgent", "AfterModel":
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update latestOutput from socket
            session.latestOutput = String(message.prefix(SessionState.Constants.maxLatestMessageLength))
            session.latestOutputRole = "assistant"
            Self.logger.debug(
                "Gemini hook processed type=assistant session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        default:
            break
        }
    }

    func processToolTracking(
        event: HookEvent,
        session: inout SessionState,
        preservingPendingApproval: Bool
    ) {
        switch event.event {
        case "PreToolUse":
            if let toolUseId = event.toolUseId, let toolName = event.tool {
                session.toolTracker.startTool(id: toolUseId, name: toolName)

                // Skip creating top-level placeholder for subagent tools
                // They'll appear under their parent Task instead
                let isSubagentTool = session.subagentState.hasActiveSubagent && toolName != "Task"
                if isSubagentTool {
                    return
                }

                let toolExists = session.chatItems.contains { $0.id == toolUseId }
                if !toolExists {
                    // Pre-allocate with expected capacity to reduce fragmentation
                    let inputCount = event.toolInput?.count ?? 0
                    var input: [String: String] = Dictionary(minimumCapacity: inputCount)
                    if let hookInput = event.toolInput {
                        for (key, value) in hookInput {
                            if let str = value.value as? String {
                                input[key] = str
                            } else if let num = value.value as? Int {
                                input[key] = String(num)
                            } else if let bool = value.value as? Bool {
                                input[key] = bool ? "true" : "false"
                            }
                        }
                    }

                    let now = Date()
                    let preview = ToolCallItem.computeInputPreview(name: toolName, input: input)

                    // Dual-write: register in tracker for O(1) lookups
                    session.toolTracker.setTool(
                        id: toolUseId, name: toolName,
                        inputPreview: preview, status: .running, timestamp: now
                    )

                    let placeholderItem = ChatHistoryItem(
                        id: toolUseId,
                        type: .toolCall(ToolCallItem(
                            name: toolName,
                            inputPreview: preview,
                            status: .running,
                            timestamp: now
                        )),
                        timestamp: now
                    )
                    session.chatItems.removeAll { item in
                        if case .toolCall = item.type { return true }
                        return false
                    }
                    session.appendChatItem(placeholderItem)
                    Self.logger.debug("Created placeholder tool entry for \(toolUseId.prefix(16), privacy: .public)")
                }
            }

        case "PostToolUse":
            if preservingPendingApproval {
                return
            }
            if let toolUseId = event.toolUseId {
                session.toolTracker.completeTool(id: toolUseId, success: true)
                // Dual-write: update tracker state
                session.toolTracker.updateToolStatus(id: toolUseId, status: .success)

                // Update chatItem status - tool completed (possibly approved via terminal)
                // Only update if still waiting for approval or running
                for i in 0..<session.chatItems.count {
                    if session.chatItems[i].id == toolUseId,
                       case .toolCall(var tool) = session.chatItems[i].type,
                       tool.status == .waitingForApproval || tool.status == .running {
                        tool.status = .success
                        session.chatItems[i] = ChatHistoryItem(
                            id: toolUseId,
                            type: .toolCall(tool),
                            timestamp: session.chatItems[i].timestamp
                        )
                        break
                    }
                }
                // Keep only the latest toolCall, discard older ones
                session.chatItems.removeAll { item in
                    if case .toolCall = item.type, item.id != toolUseId { return true }
                    return false
                }
            }

        default:
            break
        }
    }

    func shouldSuppressPendingApprovalCompletion(for event: HookEvent, session: SessionState) -> Bool {
        guard event.event == "PostToolUse",
              let activePermission = session.activePermission,
              let toolUseId = event.toolUseId
        else {
            return false
        }

        return activePermission.toolUseId == toolUseId
    }

    func preservedPendingApprovalContext(
        for event: HookEvent,
        session: SessionState,
        newPhase: SessionPhase
    ) -> PermissionContext? {
        guard !newPhase.isWaitingForApproval,
              event.event != "PermissionRequest",
              event.event != "SessionEnd",
              event.event != "Stop",
              event.status != "ended",
              !event.isAskUserQuestionRequest,
              case .none = event.intervention else {
            return nil
        }

        if let activePermission = session.activePermission {
            return activePermission
        }

        return pendingApprovalContext(in: session, preferring: event.toolUseId)
    }

    func pendingApprovalContext(
        in session: SessionState,
        preferring toolUseId: String?
    ) -> PermissionContext? {
        if let toolUseId,
           let preferredMatch = pendingApprovalItem(in: session, matching: toolUseId) {
            return preferredMatch
        }

        return pendingApprovalItem(in: session)
    }

    func pendingApprovalItem(
        in session: SessionState,
        matching toolUseId: String? = nil
    ) -> PermissionContext? {
        guard let match = session.toolTracker.pendingApprovalTool(matching: toolUseId) else {
            return nil
        }
        return PermissionContext(
            toolUseId: match.id,
            toolName: match.tool.name,
            toolInput: nil,
            receivedAt: match.tool.timestamp
        )
    }

    struct PendingHookResponse {
        let toolUseId: String
        let kind: SessionInterventionKind
        let ingress: SessionIngress
    }

    nonisolated static func cancelPendingHookResponse(
        toolUseId: String,
        ingress: SessionIngress
    ) {
        Task { @MainActor in
            switch ingress {
            case .remoteBridge:
                RemoteConnectorManager.shared.respondToPermission(
                    toolUseId: toolUseId,
                    decision: "cancel"
                )
            case .hookBridge:
                HookSocketServer.shared.cancelPendingPermission(toolUseId: toolUseId)
            case .codexAppServer, .nativeRuntime, .desktopAppMonitor:
                break
            }
        }
    }

    nonisolated func shouldQueuePendingQuestionIntervention(
        _ intervention: SessionIntervention,
        in session: SessionState
    ) -> Bool {
        intervention.kind == .question
            && intervention.supportsInlineResponse
            && session.clientInfo.kind == .claudeCode
    }

    func enqueuePendingQuestionIntervention(
        _ intervention: SessionIntervention,
        in session: inout SessionState
    ) {
        if let current = session.intervention,
           shouldQueuePendingQuestionIntervention(current, in: session),
           !session.pendingInterventions.contains(where: { interventionsMatch($0, current) }) {
            session.pendingInterventions.insert(current, at: 0)
        }

        if let index = session.pendingInterventions.firstIndex(where: { interventionsMatch($0, intervention) }) {
            session.pendingInterventions[index] = intervention
        } else {
            session.pendingInterventions.append(intervention)
            if session.pendingInterventions.count > SessionState.maxPendingInterventions {
                session.pendingInterventions.removeFirst(session.pendingInterventions.count - SessionState.maxPendingInterventions)
            }
        }

        if let current = session.intervention,
           shouldQueuePendingQuestionIntervention(current, in: session),
           interventionsMatch(current, intervention) {
            session.intervention = intervention
            return
        }

        if let current = session.intervention,
           shouldQueuePendingQuestionIntervention(current, in: session),
           session.pendingInterventions.contains(where: { interventionsMatch($0, current) }) {
            return
        }

        session.intervention = session.pendingInterventions.first
    }

    func clearCurrentIntervention(
        in session: inout SessionState,
        nextPhase: SessionPhase
    ) {
        if let intervention = session.intervention {
            removePendingIntervention(intervention, from: &session)
        }

        if let nextIntervention = session.pendingInterventions.first {
            session.intervention = nextIntervention
            if nextIntervention.kind == .question {
                session.phase = .waitingForInput
            }
            return
        }

        session.intervention = nil
        if session.phase.canTransition(to: nextPhase) || session.phase == nextPhase {
            session.phase = nextPhase
        }
    }

    func removePendingIntervention(
        _ intervention: SessionIntervention,
        from session: inout SessionState
    ) {
        session.pendingInterventions.removeAll { queued in
            interventionsMatch(queued, intervention)
        }
    }

    nonisolated func interventionsMatch(
        _ lhs: SessionIntervention,
        _ rhs: SessionIntervention
    ) -> Bool {
        if lhs.id == rhs.id {
            return true
        }

        let lhsToolUseIds = Set(pendingHookResponseToolUseIdCandidates(for: lhs))
        guard !lhsToolUseIds.isEmpty else { return false }
        let rhsToolUseIds = Set(pendingHookResponseToolUseIdCandidates(for: rhs))
        return !lhsToolUseIds.isDisjoint(with: rhsToolUseIds)
    }

    nonisolated func pendingHookResponseToolUseIdCandidates(for intervention: SessionIntervention) -> [String] {
        [
            intervention.metadata["originalToolUseId"],
            intervention.metadata["toolUseId"],
            intervention.metadata["tool_use_id"],
            intervention.id
        ].compactMap { value -> String? in
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    func pendingHookResponse(in session: SessionState) -> PendingHookResponse? {
        if let activePermission = session.activePermission,
           !activePermission.toolUseId.isEmpty {
            return PendingHookResponse(
                toolUseId: activePermission.toolUseId,
                kind: .approval,
                ingress: session.ingress
            )
        }

        guard let intervention = session.intervention,
              intervention.supportsInlineResponse,
              let toolUseId = pendingHookResponseToolUseId(for: intervention) else {
            return nil
        }

        return PendingHookResponse(
            toolUseId: toolUseId,
            kind: intervention.kind,
            ingress: session.ingress
        )
    }

    nonisolated func pendingHookResponseToolUseId(for intervention: SessionIntervention) -> String? {
        pendingHookResponseToolUseIdCandidates(for: intervention).first
    }

    func cancelOrphanedPendingHookResponse(
        _ previous: PendingHookResponse?,
        in session: inout SessionState,
        reason: String
    ) {
        guard let previous,
              !isPendingHookResponseVisible(previous, in: session) else {
            return
        }

        let sessionIdPrefix = String(session.sessionId.prefix(8))
        let toolUseIdPrefix = String(previous.toolUseId.prefix(12))
        Self.logger.notice(
            "Cancelling orphaned pending hook response session=\(sessionIdPrefix, privacy: .public) tool=\(toolUseIdPrefix, privacy: .public) reason=\(reason, privacy: .public)"
        )
        if previous.kind == .approval {
            updateToolStatus(in: &session, toolId: previous.toolUseId, status: .error)
            clearResolvedApprovalIntervention(in: &session, toolUseId: previous.toolUseId)
        }
        pendingHookResponseCancellationHandler(previous.toolUseId, previous.ingress)
    }

    func isPendingHookResponseVisible(
        _ pending: PendingHookResponse,
        in session: SessionState
    ) -> Bool {
        if pending.kind == .approval,
           session.activePermission?.toolUseId == pending.toolUseId {
            return true
        }

        guard let intervention = session.intervention,
              intervention.kind == pending.kind,
              intervention.supportsInlineResponse else {
            return session.pendingInterventions.contains { intervention in
                intervention.kind == pending.kind
                    && intervention.supportsInlineResponse
                    && intervention.matchesResolvedToolUseId(pending.toolUseId)
            }
        }

        return intervention.matchesResolvedToolUseId(pending.toolUseId)
            || session.pendingInterventions.contains { intervention in
                intervention.kind == pending.kind
                    && intervention.supportsInlineResponse
                    && intervention.matchesResolvedToolUseId(pending.toolUseId)
            }
    }

    func processSubagentTracking(event: HookEvent, session: inout SessionState) {
        switch event.event {
        case "PreToolUse":
            if event.tool == "Task", let toolUseId = event.toolUseId {
                let description = event.toolInput?["description"]?.value as? String
                session.subagentState.startTask(taskToolId: toolUseId, description: description)
                Self.logger.debug("Started Task subagent tracking: \(toolUseId.prefix(12), privacy: .public)")
            }

        case "PostToolUse":
            if event.tool == "Task" {
                Self.logger.debug("PostToolUse for Task received (subagent still running)")
            }

        case "SubagentStop":
            // SubagentStop fires when a subagent completes - stop tracking
            // Subagent tools are populated from agent file in processFileUpdated
            Self.logger.debug("SubagentStop received")

        default:
            break
        }
    }

    // MARK: - Subagent Event Handlers

    /// Handle subagent started event
    func processSubagentStarted(sessionId: String, taskToolId: String) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.startTask(taskToolId: taskToolId)
        sessions[sessionId] = session
    }

    /// Handle subagent tool executed event
    func processSubagentToolExecuted(sessionId: String, tool: SubagentToolCall) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.addSubagentTool(tool)
        sessions[sessionId] = session
    }

    /// Handle subagent tool completed event
    func processSubagentToolCompleted(sessionId: String, toolId: String, status: ToolStatus) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.updateSubagentToolStatus(toolId: toolId, status: status)
        if status == .error {
            if session.completedErrorToolIDs.count >= SessionState.maxCompletedErrorToolIDs {
                session.completedErrorToolIDs.removeAll(keepingCapacity: true)
            }
            session.completedErrorToolIDs.insert(toolId)
        }
        sessions[sessionId] = session
        if status == .error {
            Task {
                await NotificationSoundService.shared.evaluateToolErrorSound(session: session)
            }
        }
    }

    /// Handle subagent stopped event
    func processSubagentStopped(sessionId: String, taskToolId: String) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.stopTask(taskToolId: taskToolId)
        sessions[sessionId] = session
        // Subagent tools will be populated from agent file in processFileUpdated
    }

    func associateQoderChildSessionIfNeeded(
        sessionId: String,
        event: HookEvent,
        session: inout SessionState
    ) {
        guard session.clientInfo.brand == .qoder else { return }
        guard !session.usesTitleOnlySubagentPresentation else { return }
        guard event.event != "Stop", event.event != "SessionEnd" else { return }
        guard (event.tool?.caseInsensitiveCompare("Agent") ?? .orderedDescending) != .orderedSame else { return }
        guard let parent = qoderParentCandidate(for: sessionId, cwd: session.cwd) else { return }

        session.linkedParentSessionId = parent.sessionId
        session.linkedSubagentDisplayTitle = qoderSubagentDisplayTitle(from: parent)
            ?? session.linkedSubagentDisplayTitle

        Self.logger.notice(
            "Linked Qoder child session child=\(sessionId, privacy: .public) parent=\(parent.sessionId, privacy: .public)"
        )
    }

    func qoderParentCandidate(for childSessionId: String, cwd: String) -> SessionState? {
        let referenceDate = Date()

        return sessions.values
            .compactMap { session -> (SessionState, Date)? in
                guard session.sessionId != childSessionId else { return nil }
                guard session.clientInfo.brand == .qoder else { return nil }
                guard session.cwd == cwd else { return nil }
                guard session.phase != .ended else { return nil }
                guard !session.usesTitleOnlySubagentPresentation else { return nil }
                guard let agentTimestamp = recentQoderAgentTimestamp(in: session) else { return nil }
                guard referenceDate.timeIntervalSince(agentTimestamp) <= qoderSubagentAssociationWindow else {
                    return nil
                }
                return (session, agentTimestamp)
            }
            .sorted { lhs, rhs in lhs.1 > rhs.1 }
            .first?
            .0
    }

    func recentQoderAgentTimestamp(in session: SessionState) -> Date? {
        for item in session.chatItems.reversed() {
            guard case .toolCall(let tool) = item.type else { continue }
            guard tool.name.caseInsensitiveCompare("Agent") == .orderedSame else { continue }
            guard tool.status == .running || tool.status == .success else { continue }
            return item.timestamp
        }

        return nil
    }

    func qoderSubagentDisplayTitle(from parent: SessionState) -> String? {
        for item in parent.chatItems.reversed() {
            guard case .toolCall(let tool) = item.type else { continue }
            guard tool.name.caseInsensitiveCompare("Agent") == .orderedSame else { continue }

            let description = tool.inputPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty {
                return "Agent · \(description)"
            }

            return "Agent"
        }

        return nil
    }

    func refreshQoderFallbackSubagentPresentation(
        for sessionId: String,
        session: inout SessionState
    ) async {
        guard session.clientInfo.brand == .qoder else { return }

        if session.isLinkedSubagentSession {
            session.heuristicSubagentDisplayTitle = nil
            return
        }

        let fallbackPresentation = await ConversationParser.shared.qoderFallbackSubagentPresentation(
            sessionId: sessionId,
            cwd: session.cwd,
            explicitFilePath: session.clientInfo.sessionFilePath
        )
        session.heuristicSubagentDisplayTitle = fallbackPresentation?.displayTitle
    }

    func syncLinkedQoderChildSessions(for parent: SessionState) {
        guard parent.clientInfo.brand == .qoder else { return }
        guard let mirroredPhase = mirroredPhaseForLinkedQoderChild(parent.phase) else { return }

        for sessionId in sessions.keys {
            guard var child = sessions[sessionId] else { continue }
            guard child.linkedParentSessionId == parent.sessionId else { continue }

            if mirroredPhase == .ended {
                guard child.phase != .ended else { continue }
                markSessionEnded(&child)
                child.lastActivity = max(child.lastActivity, parent.lastActivity)
                sessions[sessionId] = child
                continue
            }

            guard child.phase != mirroredPhase else { continue }
            guard child.phase.canTransition(to: mirroredPhase) else { continue }

            child.phase = mirroredPhase
            child.lastActivity = max(child.lastActivity, parent.lastActivity)
            sessions[sessionId] = child
        }
    }

    func mirroredPhaseForLinkedQoderChild(_ phase: SessionPhase) -> SessionPhase? {
        switch phase {
        case .processing:
            return nil
        case .idle:
            return .idle
        case .compacting:
            return .compacting
        case .waitingForInput:
            return .waitingForInput
        case .waitingForApproval(let context):
            return .waitingForApproval(context)
        case .ended:
            return .ended
        }
    }

    // MARK: - Permission Processing

    func processPermissionAutoApprovalChanged(sessionId: String, isEnabled: Bool) {
        guard var session = sessions[sessionId] else { return }
        session.autoApprovePermissions = isEnabled
        sessions[sessionId] = session
    }

    func processPermissionApproved(sessionId: String, toolUseId: String) async {
        guard var session = sessions[sessionId] else { return }

        // Update tool status in chat history first
        updateToolStatus(in: &session, toolId: toolUseId, status: .running)

        // Check if there are other tools still waiting for approval
        if let nextPending = findNextPendingTool(in: session, excluding: toolUseId) {
            // Another tool is waiting - stay in waitingForApproval with that tool's context
            let newPhase = SessionPhase.waitingForApproval(PermissionContext(
                toolUseId: nextPending.id,
                toolName: nextPending.name,
                toolInput: nil,  // We don't have the input stored in chatItems
                receivedAt: nextPending.timestamp
            ))
            if session.phase.canTransition(to: newPhase) {
                session.phase = newPhase
                Self.logger.debug("Switched to next pending tool: \(nextPending.id.prefix(12), privacy: .public)")
            }
        } else {
            // No more pending tools - transition to processing
            if case .waitingForApproval(let ctx) = session.phase, ctx.toolUseId == toolUseId {
                if session.phase.canTransition(to: .processing) {
                    session.phase = .processing
                }
            } else if case .waitingForApproval = session.phase {
                // The approved tool wasn't the one in phase context, but no others pending
                // This can happen if tools were approved out of order
                if session.phase.canTransition(to: .processing) {
                    session.phase = .processing
                }
            }
        }

        clearResolvedApprovalIntervention(in: &session, toolUseId: toolUseId)
        sessions[sessionId] = session
    }

    // MARK: - Tool Completion Processing

    /// Process a tool completion event (from JSONL detection)
    /// This is the authoritative handler for tool completions - ensures consistent state updates
    func processToolCompleted(sessionId: String, toolUseId: String, result: ToolCompletionResult) async {
        guard var session = sessions[sessionId] else { return }

        // Check if this tool is already completed (avoid duplicate processing)
        if let existingItem = session.chatItems.first(where: { $0.id == toolUseId }),
           case .toolCall(let tool) = existingItem.type,
           tool.status == .success || tool.status == .error || tool.status == .interrupted {
            _ = clearResolvedToolCompletionIntervention(in: &session, toolUseId: toolUseId)
            sessions[sessionId] = session
            return
        }

        // Update the tool status
        for i in 0..<session.chatItems.count {
            if session.chatItems[i].id == toolUseId,
               case .toolCall(var tool) = session.chatItems[i].type {
                tool.status = result.status
                session.chatItems[i] = ChatHistoryItem(
                    id: toolUseId,
                    type: .toolCall(tool),
                    timestamp: session.chatItems[i].timestamp
                )
                Self.logger.debug(
                    "Tool \(toolUseId.prefix(12), privacy: .public) completed with status=\(result.status.description, privacy: .public)"
                )
                break
            }
        }

        // Update session phase if needed
        // If the completed tool was the one in the phase context, switch to next pending or processing
        if case .waitingForApproval(let ctx) = session.phase, ctx.toolUseId == toolUseId {
            if let nextPending = findNextPendingTool(in: session, excluding: toolUseId) {
                let newPhase = SessionPhase.waitingForApproval(PermissionContext(
                    toolUseId: nextPending.id,
                    toolName: nextPending.name,
                    toolInput: nil,
                    receivedAt: nextPending.timestamp
                ))
                session.phase = newPhase
                Self.logger.debug("Switched to next pending tool after completion: \(nextPending.id.prefix(12), privacy: .public)")
            } else {
                if session.phase.canTransition(to: .processing) {
                    session.phase = .processing
                }
            }
        }

        if result.status == .error {
            if session.completedErrorToolIDs.count >= SessionState.maxCompletedErrorToolIDs {
                session.completedErrorToolIDs.removeAll(keepingCapacity: true)
            }
            session.completedErrorToolIDs.insert(toolUseId)
        }

        _ = clearResolvedToolCompletionIntervention(in: &session, toolUseId: toolUseId)
        sessions[sessionId] = session

        if result.status == .error {
            await NotificationSoundService.shared.evaluateToolErrorSound(session: session)
        }
    }

    func clearResolvedApprovalIntervention(in session: inout SessionState, toolUseId: String) {
        guard let intervention = session.intervention,
              intervention.kind == .approval,
              intervention.matchesResolvedToolUseId(toolUseId) else {
            return
        }

        session.intervention = nil
    }

    @discardableResult
    func clearResolvedToolCompletionIntervention(in session: inout SessionState, toolUseId: String) -> Bool {
        guard let intervention = session.intervention,
              intervention.matchesResolvedToolUseId(toolUseId) else {
            return false
        }

        switch intervention.kind {
        case .approval:
            session.intervention = nil
            return true
        case .question:
            session.intervention = nil
            if session.phase == .waitingForInput {
                session.phase = .processing
            }
            return true
        }
    }

    /// Find the next tool waiting for approval (excluding a specific tool ID)
    func findNextPendingTool(in session: SessionState, excluding toolId: String) -> (id: String, name: String, timestamp: Date)? {
        for item in session.chatItems {
            if item.id == toolId { continue }
            if case .toolCall(let tool) = item.type, tool.status == .waitingForApproval {
                return (id: item.id, name: tool.name, timestamp: item.timestamp)
            }
        }
        return nil
    }

    func processPermissionDenied(sessionId: String, toolUseId: String, reason: String?) async {
        guard var session = sessions[sessionId] else { return }

        // Update tool status in chat history first
        updateToolStatus(in: &session, toolId: toolUseId, status: .error)

        // Check if there are other tools still waiting for approval
        if let nextPending = findNextPendingTool(in: session, excluding: toolUseId) {
            // Another tool is waiting - stay in waitingForApproval with that tool's context
            let newPhase = SessionPhase.waitingForApproval(PermissionContext(
                toolUseId: nextPending.id,
                toolName: nextPending.name,
                toolInput: nil,
                receivedAt: nextPending.timestamp
            ))
            if session.phase.canTransition(to: newPhase) {
                session.phase = newPhase
                Self.logger.debug("Switched to next pending tool after denial: \(nextPending.id.prefix(12), privacy: .public)")
            }
        } else {
            // No more pending tools - transition to processing (Claude will handle denial)
            if case .waitingForApproval(let ctx) = session.phase, ctx.toolUseId == toolUseId {
                if session.phase.canTransition(to: .processing) {
                    session.phase = .processing
                }
            } else if case .waitingForApproval = session.phase {
                // The denied tool wasn't the one in phase context, but no others pending
                if session.phase.canTransition(to: .processing) {
                    session.phase = .processing
                }
            }
        }

        clearResolvedApprovalIntervention(in: &session, toolUseId: toolUseId)
        sessions[sessionId] = session
    }

    func processSocketFailure(sessionId: String, toolUseId: String) async {
        guard var session = sessions[sessionId] else { return }

        // Mark the failed tool's status as error
        updateToolStatus(in: &session, toolId: toolUseId, status: .error)

        // Check if there are other tools still waiting for approval
        if let nextPending = findNextPendingTool(in: session, excluding: toolUseId) {
            // Another tool is waiting - switch to that tool's context
            let newPhase = SessionPhase.waitingForApproval(PermissionContext(
                toolUseId: nextPending.id,
                toolName: nextPending.name,
                toolInput: nil,
                receivedAt: nextPending.timestamp
            ))
            if session.phase.canTransition(to: newPhase) {
                session.phase = newPhase
                Self.logger.debug("Switched to next pending tool after socket failure: \(nextPending.id.prefix(12), privacy: .public)")
            }
        } else {
            // No more pending tools - clear permission state
            if case .waitingForApproval(let ctx) = session.phase, ctx.toolUseId == toolUseId {
                session.phase = .idle
            } else if case .waitingForApproval = session.phase {
                // The failed tool wasn't in phase context, but no others pending
                session.phase = .idle
            }
        }

        sessions[sessionId] = session
    }

    func processInterventionResolved(
        sessionId: String,
        nextPhase: SessionPhase,
        submittedAnswers: [String: [String]]?
    ) async {
        guard var session = sessions[sessionId] else { return }
        if let intervention = session.intervention,
           shouldAwaitExternalContinuationAfterResolving(intervention, in: session) {
            removePendingIntervention(intervention, from: &session)
            session.intervention = intervention.markingAwaitingExternalContinuation(
                actorName: session.interactionDisplayName,
                selectedAnswers: submittedAnswers
            )
            session.phase = .waitingForInput
        } else {
            clearCurrentIntervention(in: &session, nextPhase: nextPhase)
        }
        session.lastActivity = Date()
        sessions[sessionId] = session
        publishState()
    }

    nonisolated func shouldAwaitExternalContinuationAfterResolving(
        _ intervention: SessionIntervention,
        in session: SessionState
    ) -> Bool {
        guard intervention.kind == .question else { return false }
        if session.clientInfo.prefersAnsweredQuestionFollowupAction {
            return true
        }
        if !intervention.supportsInlineResponse {
            return true
        }
        return intervention.id.hasPrefix("qoder-question-")
    }

}
