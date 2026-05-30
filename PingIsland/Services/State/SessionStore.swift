//
//  SessionStore.swift
//  PingIsland
//
//  Central state manager for all tracked sessions.
//  Single source of truth - all state mutations flow through process().
//

import AppKit
import Combine
import Darwin
import Foundation
import os.log

/// Central state manager for all tracked sessions
/// Uses Swift actor for thread-safe state mutations
actor SessionStore {
    static let shared = SessionStore()

    struct SessionDiagnosticsSnapshot: Codable, Sendable {
        let sessionId: String
        let provider: String
        let ingress: String
        let phase: String
        let cwd: String
        let projectName: String
        let displayTitle: String
        let effectiveDisplayTitle: String
        let sessionName: String?
        let previewText: String?
        let lastMessage: String?
        let clientKind: String
        let clientName: String?
        let sessionFilePath: String?
        let presentationMode: String
        let usesTitleOnlySubagentPresentation: Bool
        let linkedParentSessionId: String?
        let linkedSubagentDisplayTitle: String?
        let codexSubagentLevel: Int?
        let codexSubagentLabel: String?
        let hasIntervention: Bool
        let chatItemCount: Int
        let lastActivity: Date
        let createdAt: Date
        let isLikelyEmptyCodexPlaceholder: Bool
    }

    /// Logger for session store (nonisolated static for cross-context access)
    nonisolated static let logger = Logger(subsystem: "com.wudanwu.pingisland", category: "Session")

    // MARK: - State

    /// All sessions keyed by sessionId (internal for CodexSessionHandler access)
    var sessions: [String: SessionState] = [:]

    /// Pending file syncs (debounced)
    private var pendingSyncs: [String: Task<Void, Never>] = [:]
    var pendingCodexPlaceholderPrunes: [String: Task<Void, Never>] = [:]
    private var pendingQoderConversationPolls: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var pendingOpenClawConversationPolls: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var pendingCodeBuddyCLIQuestionPolls: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    var codexSessionAliases: [String: String] = [:]
    var ignoredCodexAuxiliaryHookSessionIds: Set<String> = []

    /// Sync debounce interval (100ms)
    private let syncDebounceNs: UInt64 = 100_000_000
    let codexHookPlaceholderPruneDelayNs: UInt64 = 10_000_000_000
    let codexAppServerPlaceholderPruneDelayNs: UInt64 = 60_000_000_000
    let codexContinuationMergeWindow: TimeInterval = 10 * 60
    private let qoderConversationPollIntervalNs: UInt64 = 250_000_000
    private let qoderConversationPollTimeoutNs: UInt64 = 120_000_000_000
    private let qoderSubagentAssociationWindow: TimeInterval = 2 * 60
    private let qoderConversationQuietPollIntervalNs: UInt64 = 2_000_000_000
    private let openClawConversationPollIntervalNs: UInt64 = 1_000_000_000
    private let openClawConversationPollTimeoutNs: UInt64 = 30_000_000_000
    private let openClawConversationQuietPollIntervalNs: UInt64 = 5_000_000_000
    private let codeBuddyCLIQuestionPollIntervalNs: UInt64 = 150_000_000
    private let codeBuddyCLIQuestionPollTimeoutNs: UInt64 = 5_000_000_000
    private let codeBuddyCLIQuestionQuietPollIntervalNs: UInt64 = 1_000_000_000

    /// Persisted session associations used to restore client routing across relaunches.
    var persistedAssociations: [String: PersistedSessionAssociation] = [:]
    var didLoadPersistedAssociations = false
    var pendingAssociationSave: Task<Void, Never>?
    private var pendingHookResponseCancellationHandler: @Sendable (String, SessionIngress) -> Void = {
        SessionStore.cancelPendingHookResponse(toolUseId: $0, ingress: $1)
    }

    /// Periodic sweep that removes sessions whose Claude process has died
    /// without delivering `SessionEnd` (Ctrl-C kill, OOM, terminal closed) and
    /// garbage-collects sessions already in `.ended` phase. Borrowed from
    /// `farouqaldori/vibe-notch`'s liveness check; runs every 5 s while the
    /// monitor is started.
    private var livenessSweepTask: Task<Void, Never>?
    private let livenessSweepIntervalNs: UInt64 = 5_000_000_000

    // MARK: - Published State (for UI)

    /// Publisher for session state changes (nonisolated for Combine subscription from any context)
    private nonisolated(unsafe) let sessionsSubject = CurrentValueSubject<[SessionState], Never>([])

    /// Public publisher for UI subscription
    nonisolated var sessionsPublisher: AnyPublisher<[SessionState], Never> {
        sessionsSubject.eraseToAnyPublisher()
    }

    // MARK: - Initialization

    private init() {}

    // MARK: - Event Processing

    /// Process any session event - the ONLY way to mutate state
    func process(_ event: SessionEvent) async {
        if event.shouldEmitProcessingLog {
            if let sessionPrefix = event.processingLogSessionPrefix {
                Self.logger.debug(
                    "Processing event=\(event.processingLogName, privacy: .public) session=\(sessionPrefix, privacy: .public)"
                )
            } else {
                Self.logger.debug("Processing event=\(event.processingLogName, privacy: .public)")
            }
        }

        switch event {
        case .hookReceived(let hookEvent):
            await processHookEvent(hookEvent)

        case .runtimeSessionStarted(let handle):
            processNativeRuntimeSessionStarted(handle)

        case .runtimeSessionStopped(let sessionId, _):
            await processSessionEnd(sessionId: sessionId)

        case .permissionApproved(let sessionId, let toolUseId):
            await processPermissionApproved(sessionId: sessionId, toolUseId: toolUseId)

        case .permissionAutoApprovalChanged(let sessionId, let isEnabled):
            processPermissionAutoApprovalChanged(sessionId: sessionId, isEnabled: isEnabled)

        case .permissionDenied(let sessionId, let toolUseId, let reason):
            await processPermissionDenied(sessionId: sessionId, toolUseId: toolUseId, reason: reason)

        case .permissionSocketFailed(let sessionId, let toolUseId):
            await processSocketFailure(sessionId: sessionId, toolUseId: toolUseId)

        case .interventionResolved(let sessionId, let nextPhase, let submittedAnswers):
            await processInterventionResolved(
                sessionId: sessionId,
                nextPhase: nextPhase,
                submittedAnswers: submittedAnswers
            )

        case .pruneTimedOutExternalContinuations(let now):
            await processTimedOutExternalContinuations(now: now)

        case .fileUpdated(let payload):
            await processFileUpdate(payload)

        case .interruptDetected(let sessionId):
            await processInterrupt(sessionId: sessionId)

        case .clearDetected(let sessionId):
            await processClearDetected(sessionId: sessionId)

        case .desktopSessionDiscovered(let info):
            processDesktopSessionDiscovered(info)

        case .desktopTurnCompleted(let sessionId):
            processDesktopTurnCompleted(sessionId: sessionId)

        case .sessionEnded(let sessionId):
            await processSessionEnd(sessionId: sessionId)

        case .sessionArchived(let sessionId):
            await archiveSession(sessionId: sessionId)

        case .loadHistory(let sessionId, let cwd):
            await loadHistoryFromFile(sessionId: sessionId, cwd: cwd)

        case .historyLoaded(let sessionId, let completedTools, let conversationInfo):
            await processHistoryLoaded(
                sessionId: sessionId,
                completedTools: completedTools,
                conversationInfo: conversationInfo
            )

        case .toolCompleted(let sessionId, let toolUseId, let result):
            await processToolCompleted(sessionId: sessionId, toolUseId: toolUseId, result: result)

        // MARK: - Subagent Events

        case .subagentStarted(let sessionId, let taskToolId):
            processSubagentStarted(sessionId: sessionId, taskToolId: taskToolId)

        case .subagentToolExecuted(let sessionId, let tool):
            processSubagentToolExecuted(sessionId: sessionId, tool: tool)

        case .subagentToolCompleted(let sessionId, let toolId, let status):
            processSubagentToolCompleted(sessionId: sessionId, toolId: toolId, status: status)

        case .subagentStopped(let sessionId, let taskToolId):
            processSubagentStopped(sessionId: sessionId, taskToolId: taskToolId)

        case .agentFileUpdated:
            // No longer used - subagent tools are populated from JSONL completion
            break
        }

        publishState()
    }

    func setPendingHookResponseCancellationHandlerForTesting(
        _ handler: (@Sendable (String, SessionIngress) -> Void)?
    ) {
        pendingHookResponseCancellationHandler = handler ?? {
            SessionStore.cancelPendingHookResponse(toolUseId: $0, ingress: $1)
        }
    }

    // MARK: - Hook Event Processing

    private func processNativeRuntimeSessionStarted(_ handle: SessionRuntimeHandle) {
        let restoredAssociation = persistedAssociation(for: handle.provider, sessionId: handle.sessionID)
        let projectName = restoredAssociation?.projectName
            ?? Self.projectName(for: handle.cwd, fallback: handle.provider.displayName)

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
            (restoredAssociation?.clientInfo ?? runtimeClientInfo).merged(with: runtimeClientInfo),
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
            sessionName: restoredAssociation?.sessionName ?? existing?.sessionName,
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
            await AgentUsageStore.shared.recordSessionActivity(session)
        }
    }

    private func processDesktopSessionDiscovered(_ info: ClaudeDesktopSessionInfo) {
        guard sessions[info.sessionId] == nil else { return }

        let clientInfo = SessionClientInfo(
            kind: .custom,
            profileID: "claude-desktop",
            name: "Claude Desktop",
            bundleIdentifier: "com.anthropic.claudefordesktop",
            origin: "desktop",
            sessionFilePath: info.auditFilePath
        )
        let projectName = info.title
            ?? Self.projectName(for: info.cwd, fallback: "Claude Desktop")
        let session = SessionState(
            sessionId: info.sessionId,
            cwd: info.cwd,
            projectName: projectName,
            provider: .claude,
            clientInfo: clientInfo,
            ingress: .desktopAppMonitor,
            sessionName: nil,
            pid: nil,
            tty: nil,
            isInTmux: false,
            phase: .idle,
            createdAt: info.createdAt
        )
        sessions[info.sessionId] = session
        Task {
            await TelemetryService.shared.recordSessionDetected(session)
            await AgentUsageStore.shared.recordSessionActivity(session)
        }
    }

    private func processDesktopTurnCompleted(sessionId: String) {
        guard var session = sessions[sessionId] else { return }
        let oldPhase = session.phase
        if session.phase.canTransition(to: .waitingForInput) {
            session.phase = .waitingForInput
            sessions[sessionId] = session
            Self.logger.info(
                "Desktop turn completed session=\(sessionId.prefix(8), privacy: .public) phase=\(oldPhase.description, privacy: .public)→waitingForInput"
            )
        }
    }

    private func processHookEvent(_ event: HookEvent) async {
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

        let tree = (event.pid != nil || event.tty != nil) ? ProcessTreeBuilder.shared.buildTree() : [:]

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
            cancelPendingCodexPlaceholderPrune(sessionId: sessionId)
            cancelPendingQoderConversationPoll(sessionId: sessionId)
            cancelPendingCodeBuddyCLIQuestionPoll(sessionId: sessionId)
            scheduleFinalSessionSync(for: session)
            Task {
                await TelemetryService.shared.recordSessionCompleted(session)
            }
            await AgentUsageStore.shared.recordHookEvent(event, resolvedSessionID: sessionId)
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
        let shouldPreserveQwenQuestionIntervention = shouldPreserveQwenQuestionIntervention(
            for: event,
            newPhase: newPhase,
            currentIntervention: session.intervention
        )
        let shouldPreserveQoderCLIQuestionIntervention = shouldPreserveQoderCLIQuestionIntervention(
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
        } else if shouldPreserveQwenQuestionIntervention {
            session.phase = .waitingForInput
        } else if shouldPreserveQoderCLIQuestionIntervention {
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
        updateOpenClawConversationPoll(for: session, event: event)
        updateCodeBuddyCLIQuestionPoll(for: session, event: event)

        await AgentUsageStore.shared.recordHookEvent(event, resolvedSessionID: sessionId)

        if event.shouldSyncFile {
            scheduleFileSync(
                sessionId: sessionId,
                cwd: event.cwd,
                explicitFilePath: session.clientInfo.sessionFilePath
            )
        } else if event.provider == .codex,
                  event.event != "SessionEnd",
                  let sessionFilePath = session.clientInfo.sessionFilePath,
                  !sessionFilePath.isEmpty {
            scheduleCodexRolloutSync(
                sessionId: sessionId,
                clientInfo: session.clientInfo,
                cwd: session.cwd
            )
        }
    }

    private nonisolated func shouldPreserveInlineIntervention(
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

    private func codeBuddyCLINotificationQuestionIntervention(
        for event: HookEvent,
        session: SessionState
    ) async -> SessionIntervention? {
        guard isCodeBuddyCLIAskUserQuestionNotification(event, session: session) else {
            return nil
        }

        return await parseCodeBuddyCLIQuestionIntervention(for: event, session: session)
    }

    private func parseCodeBuddyCLIQuestionIntervention(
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

    private func parseCodeBuddyCLIQuestionIntervention(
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

    private nonisolated func isCodeBuddyCLIAskUserQuestionNotification(
        _ event: HookEvent,
        session: SessionState
    ) -> Bool {
        event.provider == .claude
            && event.event == "Notification"
            && event.notificationType == "permission_prompt"
            && (event.clientInfo.isCodeBuddyCLIClient || session.clientInfo.isCodeBuddyCLIClient)
            && Self.isAskUserQuestionNotificationMessage(event.message)
    }

    private nonisolated static func isAskUserQuestionNotificationMessage(_ message: String?) -> Bool {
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

    private func createSession(from event: HookEvent) -> SessionState {
        let restoredAssociation = persistedAssociation(for: event.provider, sessionId: event.sessionId)
        let resolvedCwd = event.cwd.isEmpty ? (restoredAssociation?.cwd ?? "") : event.cwd
        let restoredCwdMatches = Self.normalizedPath(restoredAssociation?.cwd ?? "")
            == Self.normalizedPath(resolvedCwd)
        let projectName = (restoredCwdMatches ? restoredAssociation?.projectName : nil)
            ?? Self.projectName(for: resolvedCwd, fallback: event.provider.displayName)
        let restoredClientInfo = restoredAssociation?.clientInfo ?? SessionClientInfo.default(for: event.provider)
        let resolvedClientInfo = normalizedClientInfo(
            restoredClientInfo.merged(with: event.clientInfo),
            provider: event.provider,
            sessionId: event.sessionId
        )

        // Read firstUserPrompt from disk when session is created (one-time read)
        var firstUserPrompt: String? = nil
        if event.provider == .claude || event.provider == .codex {
            let sessionFile = ConversationParser.sessionFilePath(
                sessionId: event.sessionId,
                cwd: resolvedCwd,
                explicitFilePath: resolvedClientInfo.sessionFilePath
            )
            Self.logger.debug("Reading firstUserPrompt from: \(sessionFile, privacy: .public)")
            if FileManager.default.fileExists(atPath: sessionFile) {
                firstUserPrompt = Self.readFirstUserPrompt(from: sessionFile)
                Self.logger.debug("firstUserPrompt result: \(firstUserPrompt ?? "nil", privacy: .public)")
            } else {
                Self.logger.debug("Session file does not exist")
            }
        }

        return SessionState(
            sessionId: event.sessionId,
            cwd: resolvedCwd,
            projectName: projectName,
            provider: event.provider,
            clientInfo: resolvedClientInfo,
            ingress: event.ingress,
            sessionName: restoredCwdMatches ? restoredAssociation?.sessionName : nil,
            pid: event.pid,
            tty: event.tty?.replacingOccurrences(of: "/dev/", with: ""),
            isInTmux: false,  // Will be updated
            phase: .idle,
            firstUserPrompt: firstUserPrompt
        )
    }

    /// Read first user prompt from JSONL file (one-time read, cached in session)
    private static func readFirstUserPrompt(from filePath: String) -> String? {
        guard let fileHandle = FileHandle(forReadingAtPath: filePath) else {
            logger.debug("readFirstUserPrompt: cannot open file")
            return nil
        }
        defer { fileHandle.closeFile() }

        // Read first 64KB to find the first user message (messages can be after meta/clear commands)
        let data = fileHandle.readData(ofLength: 64 * 1024)
        guard let content = String(data: data, encoding: .utf8) else {
            logger.debug("readFirstUserPrompt: cannot decode data")
            return nil
        }

        logger.debug("readFirstUserPrompt: read \(data.count) bytes")

        let lines = content.components(separatedBy: "\n")
        for line in lines {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = json["type"] as? String,
                  type == "user",
                  json["isMeta"] as? Bool != true,
                  let message = json["message"] as? [String: Any] else {
                continue
            }

            // Extract text from all content blocks, concatenating displayable text
            if let contentArray = message["content"] as? [[String: Any]] {
                var combined = ""
                for block in contentArray {
                    if block["type"] as? String == "text",
                       let text = block["text"] as? String,
                       !text.isEmpty,
                       isDisplayableUserText(text) {
                        if !combined.isEmpty { combined += " " }
                        combined += text
                    }
                }
                if !combined.isEmpty {
                    return Self.sanitizeForSingleLine(combined, maxLength: SessionState.maxFirstPromptLength)
                }
            } else if let text = message["content"] as? String, !text.isEmpty,
                      isDisplayableUserText(text) {
                return Self.sanitizeForSingleLine(text, maxLength: SessionState.maxFirstPromptLength)
            }
        }

        return nil
    }

    /// Replace newlines with spaces and truncate for single-line display
    private static func sanitizeForSingleLine(_ text: String, maxLength: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return String(collapsed.prefix(maxLength))
    }

    /// Check if text is displayable (not command tags or caveats)
    private static func isDisplayableUserText(_ text: String) -> Bool {
        !text.hasPrefix("<command-name>")
            && !text.hasPrefix("<local-command")
            && !text.hasPrefix("Caveat:")
            && !text.hasPrefix("<local-command-caveat>")
    }

    private nonisolated func applyHookWorkspace(_ incomingCwd: String, to session: inout SessionState) {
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

    private func processToolTracking(event: HookEvent, session: inout SessionState) {
        processToolTracking(event: event, session: &session, preservingPendingApproval: false)
    }

    private func shouldCaptureHookMessage(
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
    private func processKimiHookCompletion(event: HookEvent, session: inout SessionState) {
        guard event.event == "Stop" else { return }
        guard session.lastMessageRole != "assistant" else { return }
        session.latestOutputRole = "assistant"
    }

    /// Build chat history items from Hermes hook events so the conversation is
    /// visible in the session detail view even without a JSONL file.
    private func appendHermesHookChatItem(event: HookEvent, session: inout SessionState) {
        switch event.event {
        case "UserPromptSubmit":
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update firstUserPrompt if not set
            if session.firstUserPrompt == nil {
                session.firstUserPrompt = String(message.prefix(SessionState.maxFirstPromptLength))
            }
            // Track latest user message independently
            session.latestUserMessage = String(message.prefix(SessionState.maxLatestMessageLength))
            Self.logger.debug(
                "Hermes hook processed type=user session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        case "Notification":
            guard event.notificationType == "assistant_message" else { return }
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update latestOutput from socket
            session.latestOutput = String(message.prefix(SessionState.maxLatestMessageLength))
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
    private func appendGeminiHookChatItem(event: HookEvent, session: inout SessionState) {
        switch event.event {
        case "BeforeAgent", "BeforeToolSelection":
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update firstUserPrompt if not set
            if session.firstUserPrompt == nil {
                session.firstUserPrompt = String(message.prefix(SessionState.maxFirstPromptLength))
            }
            // Track latest user message independently
            session.latestUserMessage = String(message.prefix(SessionState.maxLatestMessageLength))
            Self.logger.debug(
                "Gemini hook processed type=user session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        case "AfterAgent", "AfterModel":
            guard let message = Self.normalizedHookMessage(event.message), !message.isEmpty else { return }
            // Update latestOutput from socket
            session.latestOutput = String(message.prefix(SessionState.maxLatestMessageLength))
            session.latestOutputRole = "assistant"
            Self.logger.debug(
                "Gemini hook processed type=assistant session=\(event.sessionId.prefix(8), privacy: .public) length=\(message.count)"
            )

        default:
            break
        }
    }

    private func processToolTracking(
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
                    var input: [String: String] = [:]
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

                    let placeholderItem = ChatHistoryItem(
                        id: toolUseId,
                        type: .toolCall(ToolCallItem(
                            name: toolName,
                            inputPreview: ToolCallItem.computeInputPreview(name: toolName, input: input),
                            status: .running
                        )),
                        timestamp: Date()
                    )
                    session.chatItems.removeAll { item in
                        if case .toolCall = item.type { return true }
                        return false
                    }
                    session.chatItems.append(placeholderItem)
                    Self.logger.debug("Created placeholder tool entry for \(toolUseId.prefix(16), privacy: .public)")
                }
            }

        case "PostToolUse":
            if preservingPendingApproval {
                return
            }
            if let toolUseId = event.toolUseId {
                session.toolTracker.completeTool(id: toolUseId, success: true)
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

    private func shouldSuppressPendingApprovalCompletion(for event: HookEvent, session: SessionState) -> Bool {
        guard event.event == "PostToolUse",
              let activePermission = session.activePermission,
              let toolUseId = event.toolUseId
        else {
            return false
        }

        return activePermission.toolUseId == toolUseId
    }

    private func preservedPendingApprovalContext(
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

    private func pendingApprovalContext(
        in session: SessionState,
        preferring toolUseId: String?
    ) -> PermissionContext? {
        if let toolUseId,
           let preferredMatch = pendingApprovalItem(in: session, matching: toolUseId) {
            return preferredMatch
        }

        return pendingApprovalItem(in: session)
    }

    private func pendingApprovalItem(
        in session: SessionState,
        matching toolUseId: String? = nil
    ) -> PermissionContext? {
        let pendingTool = session.chatItems
            .reversed()
            .first { item in
                guard case .toolCall(let tool) = item.type,
                      tool.status == .waitingForApproval else {
                    return false
                }
                guard let toolUseId else {
                    return true
                }
                return item.id == toolUseId
            }

        guard let pendingTool,
              case .toolCall(let tool) = pendingTool.type else {
            return nil
        }

        return PermissionContext(
            toolUseId: pendingTool.id,
            toolName: tool.name,
            toolInput: nil,
            receivedAt: pendingTool.timestamp
        )
    }

    private struct PendingHookResponse {
        let toolUseId: String
        let kind: SessionInterventionKind
        let ingress: SessionIngress
    }

    private nonisolated static func cancelPendingHookResponse(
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

    private nonisolated func shouldQueuePendingQuestionIntervention(
        _ intervention: SessionIntervention,
        in session: SessionState
    ) -> Bool {
        intervention.kind == .question
            && intervention.supportsInlineResponse
            && session.clientInfo.kind == .claudeCode
    }

    private func enqueuePendingQuestionIntervention(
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

    private func clearCurrentIntervention(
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

    private func removePendingIntervention(
        _ intervention: SessionIntervention,
        from session: inout SessionState
    ) {
        session.pendingInterventions.removeAll { queued in
            interventionsMatch(queued, intervention)
        }
    }

    private nonisolated func interventionsMatch(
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

    private func pendingHookResponse(in session: SessionState) -> PendingHookResponse? {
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

    private func cancelOrphanedPendingHookResponse(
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

    private func isPendingHookResponseVisible(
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

    private func processSubagentTracking(event: HookEvent, session: inout SessionState) {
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
    private func processSubagentStarted(sessionId: String, taskToolId: String) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.startTask(taskToolId: taskToolId)
        sessions[sessionId] = session
    }

    /// Handle subagent tool executed event
    private func processSubagentToolExecuted(sessionId: String, tool: SubagentToolCall) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.addSubagentTool(tool)
        sessions[sessionId] = session
        Task {
            await AgentUsageStore.shared.recordSubagentTool(sessionID: sessionId, tool: tool)
        }
    }

    /// Handle subagent tool completed event
    private func processSubagentToolCompleted(sessionId: String, toolId: String, status: ToolStatus) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.updateSubagentToolStatus(toolId: toolId, status: status)
        if status == .error {
            session.completedErrorToolIDs.insert(toolId)
        }
        sessions[sessionId] = session
    }

    /// Handle subagent stopped event
    private func processSubagentStopped(sessionId: String, taskToolId: String) {
        guard var session = sessions[sessionId] else { return }
        session.subagentState.stopTask(taskToolId: taskToolId)
        sessions[sessionId] = session
        // Subagent tools will be populated from agent file in processFileUpdated
    }

    private func associateQoderChildSessionIfNeeded(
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

    private func qoderParentCandidate(for childSessionId: String, cwd: String) -> SessionState? {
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

    private func recentQoderAgentTimestamp(in session: SessionState) -> Date? {
        for item in session.chatItems.reversed() {
            guard case .toolCall(let tool) = item.type else { continue }
            guard tool.name.caseInsensitiveCompare("Agent") == .orderedSame else { continue }
            guard tool.status == .running || tool.status == .success else { continue }
            return item.timestamp
        }

        return nil
    }

    private func qoderSubagentDisplayTitle(from parent: SessionState) -> String? {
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

    private func refreshQoderFallbackSubagentPresentation(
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

    private func syncLinkedQoderChildSessions(for parent: SessionState) {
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

    private func mirroredPhaseForLinkedQoderChild(_ phase: SessionPhase) -> SessionPhase? {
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

    /// Parse ISO8601 timestamp string
    private func parseTimestamp(_ timestampStr: String?) -> Date? {
        guard let str = timestampStr else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: str)
    }

    // MARK: - Permission Processing

    private func processPermissionAutoApprovalChanged(sessionId: String, isEnabled: Bool) {
        guard var session = sessions[sessionId] else { return }
        session.autoApprovePermissions = isEnabled
        sessions[sessionId] = session
    }

    private func processPermissionApproved(sessionId: String, toolUseId: String) async {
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
    private func processToolCompleted(sessionId: String, toolUseId: String, result: ToolCompletionResult) async {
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
            session.completedErrorToolIDs.insert(toolUseId)
        }

        _ = clearResolvedToolCompletionIntervention(in: &session, toolUseId: toolUseId)
        sessions[sessionId] = session
    }

    private func clearResolvedApprovalIntervention(in session: inout SessionState, toolUseId: String) {
        guard let intervention = session.intervention,
              intervention.kind == .approval,
              intervention.matchesResolvedToolUseId(toolUseId) else {
            return
        }

        session.intervention = nil
    }

    @discardableResult
    private func clearResolvedToolCompletionIntervention(in session: inout SessionState, toolUseId: String) -> Bool {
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
    private func findNextPendingTool(in session: SessionState, excluding toolId: String) -> (id: String, name: String, timestamp: Date)? {
        for item in session.chatItems {
            if item.id == toolId { continue }
            if case .toolCall(let tool) = item.type, tool.status == .waitingForApproval {
                return (id: item.id, name: tool.name, timestamp: item.timestamp)
            }
        }
        return nil
    }

    private func processPermissionDenied(sessionId: String, toolUseId: String, reason: String?) async {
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

    private func processSocketFailure(sessionId: String, toolUseId: String) async {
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

    private func processInterventionResolved(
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

    private nonisolated func shouldAwaitExternalContinuationAfterResolving(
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

    // MARK: - File Update Processing

    private func processFileUpdate(_ payload: FileUpdatePayload) async {
        guard var session = sessions[payload.sessionId] else { return }

        // Determine if this should resume an ended session.
        // On clear detected, don't resume.
        if !payload.clearDetected {
            if session.phase == .ended {
                session.phase = .processing
            }
            session.lastActivity = Date()
            promoteSessionForTranscriptActivity(&session, allowEndedResume: true)
        }

        // Update display state from incremental parse result
        if let conversationInfo = payload.conversationInfo {
            if session.firstUserPrompt == nil, let firstUserMessage = conversationInfo.firstUserMessage {
                session.firstUserPrompt = firstUserMessage
            }
            if let lastMessage = conversationInfo.lastMessage {
                session.latestOutput = lastMessage
                session.latestOutputRole = conversationInfo.lastMessageRole
            }
            if let latestUser = conversationInfo.latestUserMessage {
                session.latestUserMessage = latestUser
            }
        }

        // Handle /clear reconciliation - reset chat items
        if payload.clearDetected {
            session.chatItems = []
            session.toolTracker = ToolTracker()
            session.subagentState = SubagentState()
            session.needsClearReconciliation = false
            Self.logger.debug("Clear detected: reset chatItems")
        } else if session.needsClearReconciliation {
            // Previous /clear was detected but no messages to rebuild from - just clear
            session.chatItems = []
            session.toolTracker = ToolTracker()
            session.subagentState = SubagentState()
            session.needsClearReconciliation = false
            Self.logger.debug("Clear reconciliation: cleared all items (no messages available)")
        }

        // Update tool statuses for completed tools
        for toolUseId in payload.completedToolIds {
            for i in 0..<session.chatItems.count {
                if session.chatItems[i].id == toolUseId,
                   case .toolCall(var tool) = session.chatItems[i].type,
                   tool.status == .running || tool.status == .waitingForApproval {
                    tool.status = .success
                    session.chatItems[i] = ChatHistoryItem(
                        id: toolUseId,
                        type: .toolCall(tool),
                        timestamp: session.chatItems[i].timestamp
                    )
                    break
                }
            }
        }

        session.toolTracker.lastSyncTime = Date()

        await applyQoderFallbackIntervention(to: &session)
        applyClaudeTranscriptQuestionFallback(to: &session)
        await refreshQoderFallbackSubagentPresentation(for: payload.sessionId, session: &session)

        sessions[payload.sessionId] = session
        publishState()

        await emitToolCompletionEvents(
            sessionId: payload.sessionId,
            session: session,
            completedToolIds: payload.completedToolIds
        )
    }

    /// Transcript updates are the strongest signal that a previously dormant session
    /// has resumed doing work. Promote recoverable idle/waiting states back into the
    /// active lane immediately so the primary list and hover dashboard react without
    /// waiting for a later hook heartbeat.
    private func promoteSessionForTranscriptActivity(
        _ session: inout SessionState,
        allowEndedResume: Bool = false
    ) {
        if session.phase == .ended {
            guard allowEndedResume else { return }
            session.phase = .processing
            return
        }
        guard !session.phase.isActive else { return }
        guard !session.needsApprovalResponse else { return }
        guard session.intervention == nil else { return }

        switch session.phase {
        case .idle, .waitingForInput:
            if session.phase.canTransition(to: .processing) {
                session.phase = .processing
            }
        case .processing, .compacting, .waitingForApproval, .ended:
            break
        }
    }

    private func resumedPhaseForFreshHookActivity(
        currentPhase: SessionPhase,
        incomingPhase: SessionPhase,
        event: HookEvent
    ) -> SessionPhase? {
        guard currentPhase == .ended else { return nil }
        guard event.event != "Stop", event.event != "SessionEnd", event.status != "ended" else {
            return nil
        }

        if incomingPhase.isActive || incomingPhase.needsAttention {
            return incomingPhase
        }

        if event.event == "UserPromptSubmit" {
            return .processing
        }

        return nil
    }

    func shouldPreserveActivePhaseDuringApparentIdle(
        session: SessionState,
        incomingPhase: SessionPhase,
        referenceDate: Date,
        previousLastActivity: Date?
    ) -> Bool {
        guard session.phase.isActive else { return false }
        guard incomingPhase == .idle else { return false }
        if session.provider == .codex {
            // Codex rollout/app-server idle describes a quiet turn, not a finished client session.
            return true
        }
        return sessionHasLiveExecutionEvidence(session)
    }

    private func sessionHasLiveExecutionEvidence(_ session: SessionState) -> Bool {
        for item in session.chatItems.reversed() {
            switch item.type {
            case .thinking:
                return true
            case .toolCall(let tool):
                return tool.status == .running
            case .assistant, .user, .interrupted:
                return false
            }
        }

        return false
    }

    func mergedLastActivity(
        existing currentValue: Date?,
        incoming newValue: Date
    ) -> Date {
        guard let currentValue else { return newValue }
        return max(currentValue, newValue)
    }

    private func processTimedOutExternalContinuations(now: Date) async {
        var didChange = false

        for sessionId in sessions.keys {
            guard var session = sessions[sessionId],
                  session.intervention?.awaitsExternalContinuation == true,
                  session.intervention?.hasTimedOutExternalContinuation(now: now) == true else {
                continue
            }

            session.intervention = nil
            if session.phase == .waitingForInput {
                session.phase = .processing
            }
            session.lastActivity = now
            sessions[sessionId] = session
            didChange = true
        }

        if didChange {
            publishState()
        }
    }

    /// Populate subagent tools for Task tools using their agent JSONL files.
    /// Without structured results, this is a no-op; subagent tools are populated from hook events.
    private func populateSubagentToolsFromAgentFiles(
        session: inout SessionState,
        cwd: String
    ) async {
        // Subagent tools are now populated exclusively from hook events (processSubagentTracking).
    }

    /// Emit toolCompleted events for tools that have results in JSONL but aren't marked complete yet
    private func emitToolCompletionEvents(
        sessionId: String,
        session: SessionState,
        completedToolIds: Set<String>
    ) async {
        var emittedToolIds: Set<String> = []

        for item in session.chatItems {
            guard case .toolCall(let tool) = item.type else { continue }

            // Emit for pending tools, plus stale interventions whose tool item
            // already looks complete but still needs UI cleanup.
            let isPendingTool = tool.status == .running || tool.status == .waitingForApproval
            let matchesCurrentIntervention = session.intervention?.matchesResolvedToolUseId(item.id) == true
            guard isPendingTool || matchesCurrentIntervention else { continue }
            guard completedToolIds.contains(item.id) else { continue }

            let result = ToolCompletionResult.completed()

            // Process the completion event (this will update state and phase consistently)
            emittedToolIds.insert(item.id)
            await process(.toolCompleted(sessionId: sessionId, toolUseId: item.id, result: result))
        }

        guard let intervention = session.intervention else { return }
        for toolUseId in completedToolIds where !emittedToolIds.contains(toolUseId) {
            guard intervention.matchesResolvedToolUseId(toolUseId) else { continue }
            let result = ToolCompletionResult.completed()
            await process(.toolCompleted(sessionId: sessionId, toolUseId: toolUseId, result: result))
        }
    }


    private func updateToolStatus(in session: inout SessionState, toolId: String, status: ToolStatus) {
        var found = false
        for i in 0..<session.chatItems.count {
            if session.chatItems[i].id == toolId,
               case .toolCall(var tool) = session.chatItems[i].type {
                tool.status = status
                session.chatItems[i] = ChatHistoryItem(
                    id: toolId,
                    type: .toolCall(tool),
                    timestamp: session.chatItems[i].timestamp
                )
                found = true
                break
            }
        }
        if !found {
            let count = session.chatItems.count
            Self.logger.warning("Tool \(toolId.prefix(16), privacy: .public) not found in chatItems (count: \(count))")
        }
    }

    private func shouldClearIntervention(for event: HookEvent, newPhase: SessionPhase, currentIntervention: SessionIntervention?) -> Bool {
        guard currentIntervention?.kind == .question else { return false }
        if currentIntervention?.awaitsExternalContinuation == true,
           event.clientInfo.prefersAnsweredQuestionFollowupAction {
            if event.event == "SessionEnd" {
                return true
            }
            return false
        }
        if event.event == "PostToolUse" {
            return isQuestionToolPostToolUse(event, matching: currentIntervention)
        }
        if event.event == "Stop" || event.event == "SessionEnd" {
            return true
        }
        if event.isAskUserQuestionRequest {
            return false
        }
        return newPhase != .waitingForInput
    }

    private func isQuestionToolPostToolUse(
        _ event: HookEvent,
        matching intervention: SessionIntervention?
    ) -> Bool {
        guard event.event == "PostToolUse" else { return false }
        let normalizedTool = event.tool?
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard normalizedTool == "askuserquestion" || normalizedTool == "askfollowupquestion" else {
            return false
        }
        guard let toolUseId = event.toolUseId else {
            return true
        }
        return intervention?.matchesResolvedToolUseId(toolUseId) == true
    }

    private func shouldPreserveQwenQuestionIntervention(
        for event: HookEvent,
        newPhase: SessionPhase,
        currentIntervention: SessionIntervention?
    ) -> Bool {
        guard event.clientInfo.isQwenCodeClient,
              event.event == "Notification",
              event.notificationType == "permission_prompt",
              currentIntervention?.kind == .question,
              newPhase != .waitingForInput else {
            return false
        }

        Self.logger.info(
            "Preserving Qwen question intervention session=\(event.sessionId, privacy: .public) event=\(event.event, privacy: .public) notification=\((event.notificationType ?? "").prefix(40), privacy: .public)"
        )
        return true
    }

    private func shouldPreserveQoderCLIQuestionIntervention(
        for event: HookEvent,
        currentIntervention: SessionIntervention?
    ) -> Bool {
        guard currentIntervention?.kind == .question,
              event.provider == .claude,
              event.event == "PostToolUse",
              event.clientInfo.normalizedForClaudeRouting().profileID == "qoder-cli" else {
            return false
        }

        let normalizedTool = event.tool?
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard normalizedTool == "askuserquestion" || normalizedTool == "askfollowupquestion" else {
            return false
        }

        if let toolUseId = event.toolUseId {
            return currentIntervention?.matchesResolvedToolUseId(toolUseId) == true
        }
        return true
    }

    /// Prevent a Notification-derived approval from overriding an existing
    /// intervention (question or real PermissionRequest approval).
    private func shouldPreserveExistingQwenIntervention(
        for event: HookEvent,
        currentIntervention: SessionIntervention?
    ) -> Bool {
        guard event.clientInfo.isQwenCodeClient,
              event.event == "Notification",
              event.notificationType == "permission_prompt",
              currentIntervention != nil else {
            return false
        }

        Self.logger.info(
            "Preserving existing Qwen intervention over notification approval session=\(event.sessionId, privacy: .public)"
        )
        return true
    }

    /// Prevent a Notification-derived waitingForApproval from overwriting an
    /// existing waitingForApproval that came from a real PermissionRequest.
    private func shouldPreserveExistingQwenApprovalPhase(
        event: HookEvent,
        session: SessionState,
        newPhase: SessionPhase
    ) -> Bool {
        guard event.clientInfo.isQwenCodeClient,
              event.event == "Notification",
              event.notificationType == "permission_prompt",
              session.phase.isWaitingForApproval,
              newPhase.isWaitingForApproval else {
            return false
        }
        return true
    }

    // MARK: - Interrupt Processing

    private func processInterrupt(sessionId: String) async {
        guard var session = sessions[sessionId] else { return }

        // Clear subagent state
        session.subagentState = SubagentState()

        // Mark running tools as interrupted
        for i in 0..<session.chatItems.count {
            if case .toolCall(var tool) = session.chatItems[i].type,
               tool.status == .running {
                tool.status = .interrupted
                session.chatItems[i] = ChatHistoryItem(
                    id: session.chatItems[i].id,
                    type: .toolCall(tool),
                    timestamp: session.chatItems[i].timestamp
                )
            }
        }

        // Transition to idle
        if session.phase.canTransition(to: .idle) {
            session.phase = .idle
        }

        sessions[sessionId] = session
        syncLinkedQoderChildSessions(for: session)
    }

    // MARK: - Clear Processing

    private func processClearDetected(sessionId: String) async {
        guard var session = sessions[sessionId] else { return }

        Self.logger.info("Processing /clear for session \(sessionId.prefix(8), privacy: .public)")

        // Mark that a clear happened - the next fileUpdated will reconcile
        // by removing items that no longer exist in the parser's state
        session.needsClearReconciliation = true
        session.lastActivity = Date()
        sessions[sessionId] = session

        Self.logger.info("/clear processed for session \(sessionId.prefix(8), privacy: .public) - marked for reconciliation")
    }

    // MARK: - Session End Processing

    private func processSessionEnd(sessionId: String) async {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        guard var session = sessions[resolvedSessionId] else {
            cancelPendingSync(sessionId: resolvedSessionId)
            cancelPendingCodexPlaceholderPrune(sessionId: resolvedSessionId)
            cancelPendingQoderConversationPoll(sessionId: resolvedSessionId)
            return
        }

        markSessionEnded(&session)
        sessions[resolvedSessionId] = session
        syncLinkedQoderChildSessions(for: session)
        cancelPendingCodexPlaceholderPrune(sessionId: resolvedSessionId)
        cancelPendingQoderConversationPoll(sessionId: resolvedSessionId)
        scheduleFinalSessionSync(for: session)
        Task {
            await TelemetryService.shared.recordSessionCompleted(session)
        }
    }

    private func archiveSession(sessionId: String) async {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        let linkedChildSessionIDs = sessions.values
            .filter { $0.linkedParentSessionId == resolvedSessionId }
            .map(\.sessionId)
        sessions.removeValue(forKey: resolvedSessionId)
        for childSessionId in linkedChildSessionIDs {
            sessions.removeValue(forKey: childSessionId)
        }
        clearCodexSessionAliases(for: resolvedSessionId)
        cancelPendingSync(sessionId: resolvedSessionId)
        cancelPendingCodexPlaceholderPrune(sessionId: resolvedSessionId)
        cancelPendingQoderConversationPoll(sessionId: resolvedSessionId)
        Task { await ConversationParser.shared.resetState(for: resolvedSessionId) }
        for childSessionId in linkedChildSessionIDs {
            clearCodexSessionAliases(for: childSessionId)
            cancelPendingSync(sessionId: childSessionId)
            cancelPendingCodexPlaceholderPrune(sessionId: childSessionId)
            cancelPendingQoderConversationPoll(sessionId: childSessionId)
            Task { await ConversationParser.shared.resetState(for: childSessionId) }
        }
    }

    /// When a new session starts for a provider, archive any active sessions from the
    /// same provider + cwd that look orphaned (process died without sending Stop).
    /// This prevents duplicate-looking sessions in the expanded list when the user
    /// quits and restarts Claude in the same project.
    private func endOrphanedSessions(
        sameProviderAs session: SessionState,
        newSessionId: String
    ) {
        let provider = session.provider
        let cwd = session.cwd
        guard !cwd.isEmpty else { return }
        guard provider == .claude else { return }
        guard session.ingress != .nativeRuntime else { return }

        var idsToArchive: [String] = []
        for (existingId, existing) in sessions {
            guard existingId != newSessionId else { continue }
            guard existing.provider == provider else { continue }
            guard existing.cwd == cwd else { continue }
            guard existing.phase != .ended else { continue }
            guard !existing.needsManualAttention else { continue }

            // Don't archive a session that still has live execution evidence
            // (running tools or thinking in progress) — it may be a legitimate
            // concurrent instance, like a Qoder parent session with a child.
            if sessionHasLiveExecutionEvidence(existing) { continue }

            // Don't archive sessions whose process is still alive — two
            // legitimate Claude instances can run in the same cwd concurrently.
            if let pid = existing.pid, pid > 0,
               Darwin.kill(pid_t(pid), 0) == 0 {
                continue
            }

            idsToArchive.append(existingId)
        }

        for id in idsToArchive {
            sessions.removeValue(forKey: id)
            clearCodexSessionAliases(for: id)
            cancelPendingSync(sessionId: id)
            cancelPendingCodexPlaceholderPrune(sessionId: id)
            cancelPendingQoderConversationPoll(sessionId: id)
        }
    }

    /// Periodically check active Claude sessions whose bridge process has died without
    /// sending a Stop event (crash, SIGKILL, terminal closed). End them so the bar
    /// doesn't keep showing dead sessions as still working.
    func pruneOrphanedSessions() {
        for (sessionId, var session) in sessions {
            guard session.provider == .claude else { continue }
            guard session.ingress != .nativeRuntime else { continue }
            guard session.phase != .ended else { continue }
            guard !session.needsManualAttention else { continue }

            let idleSeconds = Date().timeIntervalSince(session.lastActivity)
            guard idleSeconds >= 300 else { continue }

            if let pid = session.pid, pid > 0 {
                if Darwin.kill(pid_t(pid), 0) != 0 && errno == ESRCH {
                    markSessionEnded(&session)
                    sessions[sessionId] = session
                }
            } else if session.phase.isActive, !sessionHasLiveExecutionEvidence(session) {
                // No PID available but session looks idle with no live evidence.
                // Transition from processing/compacting to idle so it doesn't
                // appear stuck as "working" indefinitely.
                if session.phase.canTransition(to: .idle) {
                    session.phase = .idle
                    sessions[sessionId] = session
                }
            }
        }
    }

    private func markSessionEnded(_ session: inout SessionState) {
        let wasAlreadyEnded = session.phase == .ended
        session.phase = .ended
        session.intervention = nil
        session.pendingInterventions.removeAll()
        session.autoApprovePermissions = false
        if !wasAlreadyEnded {
            session.lastActivity = Date()
        }
        // Prune heavy data for ended sessions to free memory.
        // The session will be fully removed by the liveness sweep.
        session.chatItems = []
        session.toolTracker = ToolTracker()
        session.subagentState = SubagentState()
    }

    // MARK: - Liveness Sweep

    /// Start the periodic sweep that removes sessions whose process is no
    /// longer alive and garbage-collects `.ended` sessions. Idempotent.
    /// Wired from `SessionMonitor.startMonitoring()`.
    func startLivenessSweep() {
        guard livenessSweepTask == nil else { return }
        let intervalNs = livenessSweepIntervalNs
        livenessSweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled else { break }
                await self?.sweepDeadOrEndedSessions()
            }
        }
    }

    /// Stop the periodic liveness sweep. Wired from
    /// `SessionMonitor.stopMonitoring()`.
    func stopLivenessSweep() {
        livenessSweepTask?.cancel()
        livenessSweepTask = nil
    }

    /// Remove sessions in `.ended` phase, plus sessions whose tracked `pid`
    /// is confirmed dead via `kill(pid, 0)`. Sessions without a `pid` are
    /// left alone (we cannot assert they are dead). Per-session pending
    /// tasks are cancelled to avoid orphan work.
    func sweepDeadOrEndedSessions() {
        var removedAny = false
        for (sessionId, session) in Array(sessions) {
            let endedReap = session.phase == .ended
            let pidIsDead: Bool = {
                guard let pid = session.pid, pid > 0 else { return false }
                return Darwin.kill(pid_t(pid), 0) != 0 && errno == ESRCH
            }()
            guard endedReap || pidIsDead else { continue }

            sessions.removeValue(forKey: sessionId)
            clearCodexSessionAliases(for: sessionId)
            cancelPendingSync(sessionId: sessionId)
            cancelPendingCodexPlaceholderPrune(sessionId: sessionId)
            cancelPendingQoderConversationPoll(sessionId: sessionId)
            cancelPendingOpenClawConversationPoll(sessionId: sessionId)
            cancelPendingCodeBuddyCLIQuestionPoll(sessionId: sessionId)
            Task { await ConversationParser.shared.resetState(for: sessionId) }
            removedAny = true
        }
        if removedAny {
            publishState()
        }
    }

    private func scheduleFinalSessionSync(for session: SessionState) {
        if let sessionFilePath = session.clientInfo.sessionFilePath, !sessionFilePath.isEmpty {
            if session.provider == .codex {
                scheduleCodexRolloutSync(
                    sessionId: session.sessionId,
                    clientInfo: session.clientInfo,
                    cwd: session.cwd
                )
            } else {
                scheduleFileSync(
                    sessionId: session.sessionId,
                    cwd: session.cwd,
                    explicitFilePath: sessionFilePath
                )
            }
            return
        }

        if session.provider == .claude, !session.cwd.isEmpty, !session.clientInfo.isHermesClient {
            scheduleFileSync(sessionId: session.sessionId, cwd: session.cwd)
        }
    }

    // MARK: - History Loading

    private func loadHistoryFromFile(sessionId: String, cwd: String) async {
        // Parse file asynchronously for tool tracking and conversation info
        await ConversationParser.shared.parseFullConversation(
            sessionId: sessionId,
            cwd: cwd,
            explicitFilePath: sessions[sessionId]?.clientInfo.sessionFilePath
        )
        let completedTools = await ConversationParser.shared.completedToolIds(for: sessionId)

        // Also parse conversationInfo (summary, lastMessage, etc.)
        let conversationInfo = await ConversationParser.shared.parse(
            sessionId: sessionId,
            cwd: cwd,
            explicitFilePath: sessions[sessionId]?.clientInfo.sessionFilePath
        )

        // Process loaded history
        await process(.historyLoaded(
            sessionId: sessionId,
            completedTools: completedTools,
            conversationInfo: conversationInfo
        ))
    }

    private func processHistoryLoaded(
        sessionId: String,
        completedTools: Set<String>,
        conversationInfo: ConversationInfo
    ) async {
        guard var session = sessions[sessionId] else { return }

        // Update display state from conversation info
        if session.firstUserPrompt == nil, let firstUserMessage = conversationInfo.firstUserMessage {
            session.firstUserPrompt = firstUserMessage
        }
        if let lastMessage = conversationInfo.lastMessage {
            session.latestOutput = lastMessage
            session.latestOutputRole = conversationInfo.lastMessageRole
        }
        if let latestUser = conversationInfo.latestUserMessage {
            session.latestUserMessage = latestUser
        }

        // Update tool statuses for completed tools
        for toolUseId in completedTools {
            for i in 0..<session.chatItems.count {
                if session.chatItems[i].id == toolUseId,
                   case .toolCall(var tool) = session.chatItems[i].type,
                   tool.status == .running || tool.status == .waitingForApproval {
                    tool.status = .success
                    session.chatItems[i] = ChatHistoryItem(
                        id: toolUseId,
                        type: .toolCall(tool),
                        timestamp: session.chatItems[i].timestamp
                    )
                    break
                }
            }
        }

        await applyQoderFallbackIntervention(to: &session)
        applyClaudeTranscriptQuestionFallback(to: &session)
        await refreshQoderFallbackSubagentPresentation(for: sessionId, session: &session)

        sessions[sessionId] = session
        await AgentUsageStore.shared.recordFileUpdate(
            session: session,
            payload: FileUpdatePayload(
                sessionId: sessionId,
                cwd: session.cwd,
                completedToolIds: completedTools,
                clearDetected: false,
                conversationInfo: conversationInfo
            )
        )
    }

    // MARK: - File Sync Scheduling

    private func scheduleFileSync(sessionId: String, cwd: String, explicitFilePath: String? = nil) {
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

    private func hasPendingCompletedToolResult(sessionId: String, completedToolIds: Set<String>) -> Bool {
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

    private func updateQoderConversationPoll(for session: SessionState, event: HookEvent) {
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

    private func scheduleQoderConversationPoll(sessionId: String) {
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

    private func finishQoderConversationPoll(sessionId: String, pollID: UUID) {
        guard pendingQoderConversationPolls[sessionId]?.id == pollID else { return }
        pendingQoderConversationPolls.removeValue(forKey: sessionId)
    }

    private func refreshQoderFallbackState(sessionId: String) async {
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

    private func updateOpenClawConversationPoll(for session: SessionState, event: HookEvent) {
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

    private func scheduleOpenClawConversationPoll(sessionId: String) {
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

    private func scheduleOpenClawConversationSync(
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

    private func cancelPendingOpenClawConversationPoll(sessionId: String) {
        pendingOpenClawConversationPolls[sessionId]?.task.cancel()
        pendingOpenClawConversationPolls.removeValue(forKey: sessionId)
    }

    private func finishOpenClawConversationPoll(sessionId: String, pollID: UUID) {
        guard pendingOpenClawConversationPolls[sessionId]?.id == pollID else { return }
        pendingOpenClawConversationPolls.removeValue(forKey: sessionId)
    }

    private func updateCodeBuddyCLIQuestionPoll(for session: SessionState, event: HookEvent) {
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

    private func scheduleCodeBuddyCLIQuestionPoll(sessionId: String) {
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

    private func refreshCodeBuddyCLIQuestionIntervention(sessionId: String) async -> Bool {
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

    private func cancelPendingCodeBuddyCLIQuestionPoll(sessionId: String) {
        pendingCodeBuddyCLIQuestionPolls[sessionId]?.task.cancel()
        pendingCodeBuddyCLIQuestionPolls.removeValue(forKey: sessionId)
    }

    private func finishCodeBuddyCLIQuestionPoll(sessionId: String, pollID: UUID) {
        guard pendingCodeBuddyCLIQuestionPolls[sessionId]?.id == pollID else { return }
        pendingCodeBuddyCLIQuestionPolls.removeValue(forKey: sessionId)
    }

    private func supplementalPollInterval(activeIntervalNs: UInt64, quietIntervalNs: UInt64) async -> UInt64? {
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

    private func scheduleCodexRolloutSync(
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

    // MARK: - State Publishing

    func publishState() {
        let prunedPlaceholderSessionIDs = pruneExpiredCodexHookPlaceholders(referenceDate: Date())
        let sortedSessions = Array(sessions.values).sorted { lhs, rhs in
            lhs.shouldSortBeforeInQueue(rhs)
        }

        var shouldPersistAssociations = false
        for sessionId in prunedPlaceholderSessionIDs {
            if removePersistedAssociation(provider: .codex, sessionId: sessionId) {
                shouldPersistAssociations = true
            }
        }
        for session in sortedSessions {
            if updatePersistedAssociationIfNeeded(from: session) {
                shouldPersistAssociations = true
            }
        }

        if shouldPersistAssociations {
            scheduleAssociationSave()
        }

        sessionsSubject.send(sortedSessions)
    }

    // MARK: - Queries

    /// Get a specific session
    func session(for sessionId: String) -> SessionState? {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        return sessions[resolvedSessionId]
    }

    func resolvedCodexSessionId(for sessionId: String) -> String {
        resolveCodexSessionAlias(sessionId)
    }

    /// Check whether a session exists without requiring `SessionState` equality.
    func containsSession(_ sessionId: String) -> Bool {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        return sessions.keys.contains(resolvedSessionId)
    }

    /// Check if there's an active permission for a session
    func hasActivePermission(sessionId: String) -> Bool {
        guard let session = sessions[sessionId] else { return false }
        if case .waitingForApproval = session.phase {
            return true
        }
        return false
    }

    /// Get all current sessions
    func allSessions() -> [SessionState] {
        Array(sessions.values)
    }

    func requestFileSync(for sessionId: String) {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        guard let session = sessions[resolvedSessionId] else { return }
        guard session.ingress != .remoteBridge else { return }

        if session.provider == .codex {
            scheduleCodexRolloutSync(
                sessionId: resolvedSessionId,
                clientInfo: session.clientInfo,
                cwd: session.cwd
            )
            return
        }

        scheduleFileSync(
            sessionId: resolvedSessionId,
            cwd: session.cwd,
            explicitFilePath: session.clientInfo.sessionFilePath
        )
    }

    func diagnosticsSnapshot() -> [SessionDiagnosticsSnapshot] {
        sessions.values
            .sorted { $0.lastActivity > $1.lastActivity }
            .map { session in
                SessionDiagnosticsSnapshot(
                    sessionId: session.sessionId,
                    provider: session.provider.rawValue,
                    ingress: session.ingress.rawValue,
                    phase: String(describing: session.phase),
                    cwd: session.cwd,
                    projectName: session.projectName,
                    displayTitle: session.displayTitle,
                    effectiveDisplayTitle: session.titleOnlySubagentDisplayTitle,
                    sessionName: session.sessionName,
                    previewText: session.previewText,
                    lastMessage: session.lastMessage,
                    clientKind: session.clientInfo.kind.rawValue,
                    clientName: session.clientInfo.name,
                    sessionFilePath: session.clientInfo.sessionFilePath,
                    presentationMode: session.usesTitleOnlySubagentPresentation ? "titleOnlySubagent" : "standard",
                    usesTitleOnlySubagentPresentation: session.usesTitleOnlySubagentPresentation,
                    linkedParentSessionId: session.linkedParentSessionId,
                    linkedSubagentDisplayTitle: session.linkedSubagentDisplayTitle,
                    codexSubagentLevel: session.codexSubagentLevel,
                    codexSubagentLabel: session.codexSubagentLabel,
                    hasIntervention: session.intervention != nil,
                    chatItemCount: session.chatItems.count,
                    lastActivity: session.lastActivity,
                    createdAt: session.createdAt,
                    isLikelyEmptyCodexPlaceholder: isLikelyEmptyCodexPlaceholder(session)
                )
            }
    }

}
