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
    let qoderSubagentAssociationWindow: TimeInterval = 2 * 60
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
    var pendingHookResponseCancellationHandler: @Sendable (String, SessionIngress) -> Void = {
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

    func resumedPhaseForFreshHookActivity(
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


    func updateToolStatus(in session: inout SessionState, toolId: String, status: ToolStatus) {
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

    func shouldClearIntervention(for event: HookEvent, newPhase: SessionPhase, currentIntervention: SessionIntervention?) -> Bool {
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

    func shouldPreserveQwenQuestionIntervention(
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

    func shouldPreserveQoderCLIQuestionIntervention(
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
    func shouldPreserveExistingQwenIntervention(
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
    func shouldPreserveExistingQwenApprovalPhase(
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
    func endOrphanedSessions(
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

    func markSessionEnded(_ session: inout SessionState) {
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

    func scheduleFinalSessionSync(for session: SessionState) {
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

    func cancelPendingCodeBuddyCLIQuestionPoll(sessionId: String) {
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
