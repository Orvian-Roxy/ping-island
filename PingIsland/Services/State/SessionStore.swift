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
    nonisolated static let logger = AppLogger.logger(category: "Session")

    // MARK: - State

    /// All sessions keyed by sessionId (internal for CodexSessionHandler access)
    var sessions: [String: SessionState] = [:]

    /// Unified pending tasks keyed by composite key ("<kind>:<sessionId>")
    var pendingSessionTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    var codexSessionAliases: [String: String] = [:]
    var ignoredCodexAuxiliaryHookSessionIds: Set<String> = []

    // Cached process tree to avoid spawning `ps` on every hook event
    var cachedProcessTree: (tree: [Int: ProcessInfo], timestamp: Date)?
    let processTreeCacheTTL: TimeInterval = 5

    /// Sync debounce interval (100ms)
    let syncDebounceNs: UInt64 = 100_000_000
    let codexHookPlaceholderPruneDelayNs: UInt64 = 10_000_000_000
    let codexAppServerPlaceholderPruneDelayNs: UInt64 = 60_000_000_000
    let codexContinuationMergeWindow: TimeInterval = 10 * 60
    let qoderConversationPollIntervalNs: UInt64 = 500_000_000
    let qoderConversationPollTimeoutNs: UInt64 = 120_000_000_000
    let qoderSubagentAssociationWindow: TimeInterval = 2 * 60
    let qoderConversationQuietPollIntervalNs: UInt64 = 2_000_000_000
    let openClawConversationPollIntervalNs: UInt64 = 1_000_000_000
    let openClawConversationPollTimeoutNs: UInt64 = 30_000_000_000
    let openClawConversationQuietPollIntervalNs: UInt64 = 5_000_000_000
    let codeBuddyCLIQuestionPollIntervalNs: UInt64 = 500_000_000
    let codeBuddyCLIQuestionPollTimeoutNs: UInt64 = 5_000_000_000
    let codeBuddyCLIQuestionQuietPollIntervalNs: UInt64 = 1_000_000_000

    // MARK: - Generic Session Task Management

    func sessionTaskKey(_ kind: String, _ sessionId: String) -> String {
        "\(kind):\(sessionId)"
    }

    func cancelSessionTask(key: String) {
        pendingSessionTasks[key]?.task.cancel()
        pendingSessionTasks.removeValue(forKey: key)
    }

    func finishSessionTask(key: String, taskID: UUID) {
        guard pendingSessionTasks[key]?.id == taskID else { return }
        pendingSessionTasks.removeValue(forKey: key)
    }

    func schedulePollingTask(
        key: String,
        activeIntervalNs: UInt64,
        quietIntervalNs: UInt64,
        timeoutNs: UInt64,
        shouldContinue: @escaping @Sendable () async -> Bool,
        refresh: @escaping @Sendable () async -> Bool
    ) {
        cancelSessionTask(key: key)
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            let startedAt = Date()
            while !Task.isCancelled {
                guard await shouldContinue() else { break }
                if await refresh() { break }
                if Date().timeIntervalSince(startedAt) * 1_000_000_000 >= Double(timeoutNs) { break }
                guard let intervalNs = await self.supplementalPollInterval(
                    activeIntervalNs: activeIntervalNs,
                    quietIntervalNs: quietIntervalNs
                ) else { break }
                try? await Task.sleep(nanoseconds: intervalNs)
            }
            await self.finishSessionTask(key: key, taskID: taskID)
        }
        pendingSessionTasks[key] = (id: taskID, task: task)
    }

    func scheduleDelayedTask(key: String, delayNs: UInt64, action: @escaping @Sendable () async -> Void) {
        cancelSessionTask(key: key)
        let taskID = UUID()
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            await action()
            await self?.finishSessionTask(key: key, taskID: taskID)
        }
        pendingSessionTasks[key] = (id: taskID, task: task)
    }

    var pendingHookResponseCancellationHandler: @Sendable (String, SessionIngress) -> Void = {
        SessionStore.cancelPendingHookResponse(toolUseId: $0, ingress: $1)
    }

    /// Periodic sweep that removes sessions whose Claude process has died
    /// without delivering `SessionEnd` (Ctrl-C kill, OOM, terminal closed) and
    /// garbage-collects sessions already in `.ended` phase. Borrowed from
    /// `farouqaldori/vibe-notch`'s liveness check; runs every 5 s while the
    /// monitor is started.
    private var livenessSweepTask: Task<Void, Never>?
    private let livenessSweepIntervalNs: UInt64 = 15_000_000_000

    // MARK: - Published State (for UI)

    /// Publisher for session state changes (nonisolated for Combine subscription from any context)
    private nonisolated(unsafe) let sessionsSubject = CurrentValueSubject<[SessionState], Never>([])

    /// Public publisher for UI subscription
    nonisolated var sessionsPublisher: AnyPublisher<[SessionState], Never> {
        sessionsSubject.removeDuplicates().eraseToAnyPublisher()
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

        case .interruptDetected(let sessionId):
            await processInterrupt(sessionId: sessionId)

        case .clearDetected(let sessionId):
            await processClearDetected(sessionId: sessionId)

        case .desktopTurnCompleted(let sessionId):
            processDesktopTurnCompleted(sessionId: sessionId)

        case .sessionEnded(let sessionId):
            await processSessionEnd(sessionId: sessionId)

        case .sessionArchived(let sessionId):
            await archiveSession(sessionId: sessionId)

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

    func updateToolStatus(in session: inout SessionState, toolId: String, status: ToolStatus) {
        // Primary: O(1) update via toolTracker
        session.toolTracker.updateToolStatus(id: toolId, status: status)

        // Secondary: keep chatItems in sync during migration
        for i in 0..<session.chatItems.count {
            if session.chatItems[i].id == toolId,
               case .toolCall(var tool) = session.chatItems[i].type {
                tool.status = status
                session.chatItems[i] = ChatHistoryItem(
                    id: toolId,
                    type: .toolCall(tool),
                    timestamp: session.chatItems[i].timestamp
                )
                break
            }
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

        // Mark running tools as interrupted (via tracker)
        session.toolTracker.interruptAllRunning()

        // Keep chatItems in sync during migration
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
            cancelSessionTask(key: sessionTaskKey("codex-prune", resolvedSessionId))
            cancelSessionTask(key: sessionTaskKey("qoder-poll", resolvedSessionId))
            return
        }

        markSessionEnded(&session)
        sessions[resolvedSessionId] = session
        syncLinkedQoderChildSessions(for: session)
        cancelSessionTask(key: sessionTaskKey("codex-prune", resolvedSessionId))
        cancelSessionTask(key: sessionTaskKey("qoder-poll", resolvedSessionId))
        scheduleFinalSessionSync(for: session)
        Task {
            await TelemetryService.shared.recordSessionCompleted(session)
        }
    }

    private func archiveSession(sessionId: String) async {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        var linkedChildSessionIDs: [String] = []
        for (id, session) in sessions where session.linkedParentSessionId == resolvedSessionId {
            linkedChildSessionIDs.append(id)
        }
        sessions.removeValue(forKey: resolvedSessionId)
        for childSessionId in linkedChildSessionIDs {
            sessions.removeValue(forKey: childSessionId)
        }
        cleanupSessionResources(sessionId: resolvedSessionId)
        for childSessionId in linkedChildSessionIDs {
            cleanupSessionResources(sessionId: childSessionId)
        }
    }

    func cleanupSessionResources(sessionId: String) {
        clearCodexSessionAliases(for: sessionId)
        let suffix = ":\(sessionId)"
        for (key, entry) in pendingSessionTasks where key.hasSuffix(suffix) {
            entry.task.cancel()
            pendingSessionTasks.removeValue(forKey: key)
        }

        Task { @MainActor in
            InterruptWatcherManager.shared.stopWatching(sessionId: sessionId)
            AgentFileWatcherManager.shared.stopWatchingSession(sessionId: sessionId)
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
            cleanupSessionResources(sessionId: id)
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
        session.completedErrorToolIDs = []
        session.latestHookMessage = nil
        session.latestOutput = nil
        session.latestOutputRole = nil
        session.latestUserMessage = nil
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
    /// is confirmed dead via `kill(pid, 0)`. Also reap idle sessions without
    /// a PID after a grace period. Per-session pending tasks are cancelled.
    func sweepDeadOrEndedSessions() {
        guard !sessions.isEmpty else { return }
        var removedAny = false
        let now = Date()
        // Use ContiguousArray for better memory locality
        for (sessionId, session) in ContiguousArray(sessions) {
            let endedReap = session.phase == .ended
            let pidIsDead: Bool = {
                guard let pid = session.pid, pid > 0 else { return false }
                return Darwin.kill(pid_t(pid), 0) != 0 && errno == ESRCH
            }()
            // Sessions without PID that have been idle too long
            let idleTooLong: Bool = {
                guard session.pid == nil || session.pid == 0 else { return false }
                guard session.phase == .idle || session.phase == .ended else { return false }
                return now.timeIntervalSince(session.lastActivity) > 600 // 10 minutes
            }()
            guard endedReap || pidIsDead || idleTooLong else { continue }

            sessions.removeValue(forKey: sessionId)
            cleanupSessionResources(sessionId: sessionId)
            removedAny = true
        }
        // Prune orphaned entries from global sets
        let activeSessionIds = Set(sessions.keys)
        let staleIgnoredIds = ignoredCodexAuxiliaryHookSessionIds.subtracting(activeSessionIds)
        if !staleIgnoredIds.isEmpty {
            ignoredCodexAuxiliaryHookSessionIds.subtract(staleIgnoredIds)
        }
        let staleAliases = codexSessionAliases.keys.filter { key in
            !activeSessionIds.contains(key) && !activeSessionIds.contains(codexSessionAliases[key] ?? "")
        }
        for key in staleAliases {
            codexSessionAliases.removeValue(forKey: key)
        }
        if removedAny {
            publishState()
        }
    }

    func scheduleFinalSessionSync(for session: SessionState) {
        // Codex rollout sync removed — hook events provide all needed state.
    }

    // MARK: - State Publishing

    private var publishScheduled = false
    private var sessionsDirty = false
    private var cachedSortedSessions: [SessionState] = []

    /// Coalesce rapid publishState() calls — schedules a publish 50ms out,
    /// cancelling any pending one so rapid mutations batch into a single emit.
    func publishState() {
        sessionsDirty = true
        guard !publishScheduled else { return }
        publishScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self else { return }
            await self.flushPublishState()
        }
    }

    private func flushPublishState() {
        publishScheduled = false
        let _ = pruneExpiredCodexHookPlaceholders(referenceDate: Date())
        if sessionsDirty {
            // Pre-allocate array with exact capacity to reduce fragmentation
            var sorted = ContiguousArray(sessions.values)
            sorted.sort { lhs, rhs in
                lhs.shouldSortBeforeInQueue(rhs)
            }
            cachedSortedSessions = Array(sorted)
            sessionsDirty = false
        }
        sessionsSubject.send(cachedSortedSessions)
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

    func requestFileSync(for sessionId: String) {
        // Codex rollout sync removed — hook events provide all needed state.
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

#if DEBUG
    struct PendingResourceCounts: Equatable, Sendable {
        let count: Int
    }

    func debugInstallPendingSessionResources(for sessionId: String) {
        let sleeper = { Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) } }
        for kind in ["codex-prune", "qoder-poll", "openclaw-poll", "codebuddy-poll"] {
            pendingSessionTasks[sessionTaskKey(kind, sessionId)] = (UUID(), sleeper())
        }
    }

    func debugPendingResourceCounts(for sessionId: String) -> PendingResourceCounts {
        let suffix = ":\(sessionId)"
        let count = pendingSessionTasks.keys.filter { $0.hasSuffix(suffix) }.count
        return PendingResourceCounts(count: count)
    }
#endif

}
