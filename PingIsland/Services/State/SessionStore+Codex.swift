import Foundation
import AppKit
import os.log
extension SessionStore {

    // MARK: - Codex Integration

    func upsertCodexSession(
        sessionId: String,
        name: String?,
        preview: String?,
        cwd: String?,
        phase: SessionPhase,
        intervention: SessionIntervention?,
        clientInfo: SessionClientInfo? = nil,
        activityAt: Date? = nil,
        metadata: [String: String] = [:]
    ) {
        let resolvedSessionId = resolveOrAdoptCodexSession(
            incomingSessionId: sessionId,
            name: name,
            preview: preview,
            cwd: cwd,
            phase: phase,
            clientInfo: clientInfo,
            firstUserPrompt: nil,
            latestUserMessage: nil,
            latestOutput: nil,
            latestOutputRole: nil,
            activityAt: activityAt ?? Date(),
            ingress: .codexAppServer
        )
        let restoredAssociation = persistedAssociation(for: .codex, sessionId: resolvedSessionId)
        let initialCwd = cwd ?? sessions[resolvedSessionId]?.cwd ?? restoredAssociation?.cwd ?? "/"
        let initialProject = restoredAssociation?.projectName
            ?? Self.projectName(for: initialCwd, fallback: name ?? "Codex")
        let existingLastActivity = sessions[resolvedSessionId]?.lastActivity
        let resolvedClientInfo = normalizedCodexClientInfo(
            restored: restoredAssociation?.clientInfo,
            incoming: clientInfo,
            sessionId: sessionId
        )

        var session = sessions[resolvedSessionId] ?? SessionState(
            sessionId: resolvedSessionId,
            cwd: initialCwd,
            projectName: initialProject,
            provider: .codex,
            clientInfo: resolvedClientInfo,
            ingress: .codexAppServer,
            sessionName: name ?? restoredAssociation?.sessionName,
            previewText: preview,
            intervention: intervention,
            phase: phase
        )

        session.provider = .codex
        session.clientInfo = normalizedClientInfo(
            session.clientInfo.merged(with: resolvedClientInfo),
            provider: .codex,
            sessionId: sessionId
        )
        if let cwd, !cwd.isEmpty {
            session.cwd = cwd
            session.projectName = Self.projectName(for: cwd, fallback: session.projectName)
        }
        if let name, !name.isEmpty {
            session.sessionName = name
        }
        if let preview, !preview.isEmpty {
            session.previewText = preview
        }
        let shouldPreserveExternalIntervention = shouldPreserveExternalCodexIntervention(
            current: session.intervention,
            incoming: intervention,
            nextPhase: phase,
            clientKind: session.clientInfo.kind
        )
        if !shouldPreserveExternalIntervention {
            session.intervention = intervention
        }
        if shouldPreserveExternalIntervention {
            if let hookPermissionPhase = restoredCodexHookPermissionPhase(from: session.intervention) {
                session.phase = hookPermissionPhase
            } else if !session.phase.needsAttention {
                session.phase = phase
            }
        } else if shouldPreserveActivePhaseDuringApparentIdle(
            session: session,
            incomingPhase: phase,
            referenceDate: activityAt ?? Date(),
            previousLastActivity: existingLastActivity
        ) {
            // Keep the fresher active state until a stronger non-idle signal arrives.
        } else if shouldPreserveActivePhaseFromStaleCodexRefresh(
            currentPhase: session.phase,
            incomingPhase: phase,
            currentLastActivity: existingLastActivity,
            incomingActivityAt: activityAt ?? Date()
        ) {
            // Keep the fresher active state until Codex catches up with a newer snapshot.
        } else if session.phase.canTransition(to: phase) || session.phase == phase {
            session.phase = phase
        } else {
            session.phase = phase
        }
        let hasIntervention: Bool
        if case .some = session.intervention {
            hasIntervention = true
        } else {
            hasIntervention = false
        }
        if shouldPreserveCodexHookPermissionIngress(session: session) {
            session.ingress = .hookBridge
        } else if session.ingress != .hookBridge || (!session.phase.needsAttention && !hasIntervention) {
            session.ingress = .codexAppServer
        }
        if shouldPreserveActivePhaseDuringApparentIdle(
            session: session,
            incomingPhase: phase,
            referenceDate: activityAt ?? Date(),
            previousLastActivity: existingLastActivity
        ) {
            session.lastActivity = existingLastActivity ?? (activityAt ?? Date())
        } else {
            session.lastActivity = mergedLastActivity(
                existing: existingLastActivity,
                incoming: activityAt ?? Date()
            )
        }

        if !metadata.isEmpty {
            var previewMetadata = session.previewText ?? ""
            if previewMetadata.isEmpty, let reason = metadata["reason"] {
                previewMetadata = reason
            }
            if !previewMetadata.isEmpty {
                session.previewText = previewMetadata
            }
        }

        let placeholderCandidate = isLikelyEmptyCodexPlaceholder(session)
        Self.logger.info(
            "Codex upsert session=\(resolvedSessionId, privacy: .public) sourceThread=\(sessionId, privacy: .public) phase=\(session.phase.description, privacy: .public) ingress=\(session.ingress.rawValue, privacy: .public) namePresent=\(name?.isEmpty == false, privacy: .public) previewPresent=\(preview?.isEmpty == false, privacy: .public) cwd=\(session.cwd, privacy: .public) filePathPresent=\(session.clientInfo.sessionFilePath?.isEmpty == false, privacy: .public) placeholderCandidate=\(placeholderCandidate, privacy: .public)"
        )
        if placeholderCandidate {
            Self.logger.notice(
                "Codex placeholder candidate retained session=\(resolvedSessionId, privacy: .public) project=\(session.projectName, privacy: .public) displayTitle=\(session.displayTitle, privacy: .public)"
            )
        }

        sessions[resolvedSessionId] = session
        publishState()
        updateCodexPlaceholderPrune(for: session)
    }

    func updateCodexThreadName(sessionId: String, name: String?) {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        guard var session = sessions[resolvedSessionId] else { return }
        session.sessionName = name
        session.lastActivity = Date()
        sessions[resolvedSessionId] = session
        publishState()
    }

    func syncCodexThreadSnapshot(
        _ snapshot: CodexThreadSnapshot,
        ingress: SessionIngress = .codexAppServer
    ) {
        let resolvedSessionId = ingress == .codexAppServer
            ? resolveOrAdoptCodexSession(
                incomingSessionId: snapshot.threadId,
                name: snapshot.name,
                preview: snapshot.displayResultText ?? snapshot.preview,
                cwd: snapshot.cwd,
                phase: snapshot.phase,
                clientInfo: snapshot.clientInfo,
                firstUserPrompt: snapshot.conversationInfo.firstUserMessage,
                latestUserMessage: snapshot.conversationInfo.latestUserMessage,
                latestOutput: snapshot.conversationInfo.lastMessage,
                latestOutputRole: snapshot.conversationInfo.lastMessageRole,
                activityAt: snapshot.updatedAt,
                ingress: ingress
            )
            : resolveCodexSessionAlias(snapshot.threadId)
        let restoredAssociation = persistedAssociation(for: .codex, sessionId: resolvedSessionId)
        let fallbackCwd = snapshot.cwd.isEmpty
            ? (sessions[resolvedSessionId]?.cwd ?? restoredAssociation?.cwd ?? "/")
            : snapshot.cwd
        let fallbackName = snapshot.name ?? snapshot.preview ?? "Codex"
        let projectName = restoredAssociation?.projectName
            ?? Self.projectName(for: fallbackCwd, fallback: fallbackName)
        let existingLastActivity = sessions[resolvedSessionId]?.lastActivity
        let resolvedClientInfo = normalizedCodexClientInfo(
            restored: restoredAssociation?.clientInfo,
            incoming: snapshot.clientInfo,
            sessionId: snapshot.threadId
        )

        var session = sessions[resolvedSessionId] ?? SessionState(
            sessionId: resolvedSessionId,
            cwd: fallbackCwd,
            projectName: projectName,
            provider: .codex,
            clientInfo: resolvedClientInfo,
            ingress: .codexAppServer,
            sessionName: snapshot.name ?? restoredAssociation?.sessionName,
            previewText: snapshot.preview,
            phase: snapshot.phase
        )

        session.provider = .codex
        session.clientInfo = normalizedClientInfo(
            session.clientInfo.merged(with: resolvedClientInfo),
            provider: .codex,
            sessionId: snapshot.threadId
        )
        session.cwd = fallbackCwd
        session.projectName = Self.projectName(for: fallbackCwd, fallback: session.projectName)
        if let name = snapshot.name, !name.isEmpty {
            session.sessionName = name
        }
        if let preview = snapshot.displayResultText, !preview.isEmpty {
            session.previewText = preview
        } else if let preview = snapshot.preview, !preview.isEmpty {
            session.previewText = preview
        }
        session.chatItems = snapshot.historyItems
        // Update display state from snapshot
        if session.firstUserPrompt == nil, let firstUserMessage = snapshot.conversationInfo.firstUserMessage {
            session.firstUserPrompt = firstUserMessage
        }
        if let lastMessage = snapshot.conversationInfo.lastMessage {
            session.latestOutput = lastMessage
            session.latestOutputRole = snapshot.conversationInfo.lastMessageRole
        }
        if let latestUser = snapshot.conversationInfo.latestUserMessage {
            session.latestUserMessage = latestUser
        }
        session.codexParentThreadId = snapshot.parentThreadId
        session.codexSubagentDepth = snapshot.subagentDepth
        session.codexSubagentNickname = snapshot.subagentNickname
        session.codexSubagentRole = snapshot.subagentRole
        let shouldPreserveExternalIntervention = !snapshot.isTurnInterrupted && shouldPreserveExternalCodexIntervention(
            current: session.intervention,
            incoming: snapshot.intervention,
            nextPhase: snapshot.phase,
            clientKind: session.clientInfo.kind
        )
        if !shouldPreserveExternalIntervention {
            session.intervention = snapshot.intervention
        }
        if shouldPreserveExternalIntervention {
            if let hookPermissionPhase = restoredCodexHookPermissionPhase(from: session.intervention) {
                session.phase = hookPermissionPhase
            } else if !session.phase.needsAttention {
                session.phase = snapshot.phase
            }
        } else if snapshot.isTurnInterrupted, snapshot.phase == .idle {
            session.phase = .idle
        } else if shouldPreserveActivePhaseDuringApparentIdle(
            session: session,
            incomingPhase: snapshot.phase,
            referenceDate: snapshot.updatedAt,
            previousLastActivity: existingLastActivity
        ) {
            // Keep the fresher active state until a stronger non-idle signal arrives.
        } else if shouldPreserveActivePhaseFromStaleCodexRefresh(
            currentPhase: session.phase,
            incomingPhase: snapshot.phase,
            currentLastActivity: existingLastActivity,
            incomingActivityAt: snapshot.updatedAt
        ) {
            // Keep the fresher active state until Codex catches up with a newer snapshot.
        } else if case .none = session.intervention {
            session.phase = snapshot.phase
        } else if snapshot.phase.needsAttention {
            session.phase = snapshot.phase
        }
        let hasIntervention: Bool
        if case .some = session.intervention {
            hasIntervention = true
        } else {
            hasIntervention = false
        }
        if shouldPreserveCodexHookPermissionIngress(session: session) {
            session.ingress = .hookBridge
        } else if ingress == .hookBridge {
            if session.ingress != .codexAppServer {
                session.ingress = .hookBridge
            }
        } else if session.ingress != .hookBridge || (!session.phase.needsAttention && !hasIntervention) {
            session.ingress = .codexAppServer
        }
        if shouldPreserveActivePhaseDuringApparentIdle(
            session: session,
            incomingPhase: snapshot.phase,
            referenceDate: snapshot.updatedAt,
            previousLastActivity: existingLastActivity
        ) {
            session.lastActivity = existingLastActivity ?? snapshot.updatedAt
        } else {
            session.lastActivity = mergedLastActivity(
                existing: existingLastActivity,
                incoming: snapshot.updatedAt
            )
        }

        let placeholderCandidate = isLikelyEmptyCodexPlaceholder(session)
        Self.logger.debug(
            "Codex snapshot sync session=\(resolvedSessionId, privacy: .public) sourceThread=\(snapshot.threadId, privacy: .public) ingress=\(ingress.rawValue, privacy: .public) historyItems=\(snapshot.historyItems.count, privacy: .public) namePresent=\(snapshot.name?.isEmpty == false, privacy: .public) previewPresent=\(snapshot.preview?.isEmpty == false, privacy: .public) filePathPresent=\(session.clientInfo.sessionFilePath?.isEmpty == false, privacy: .public) placeholderCandidate=\(placeholderCandidate, privacy: .public)"
        )

        sessions[resolvedSessionId] = session
        publishState()
        updateCodexPlaceholderPrune(for: session)
    }

    func shouldPreserveExternalCodexIntervention(
        current: SessionIntervention?,
        incoming: SessionIntervention?,
        nextPhase: SessionPhase,
        clientKind: SessionClientKind
    ) -> Bool {
        guard let current else {
            return false
        }

        if let incoming,
           incoming.metadata["source"] == "codex_rollout_request_user_input",
           incoming.metadata["responseMode"] == "external_only",
           current.kind == .question,
           current.metadata["responseMode"] != "external_only" {
            return true
        }

        if case .some = incoming {
            return false
        }

        let source = current.metadata["source"] ?? ""
        if source == "codex_hook_permission" {
            return !nextPhase.needsAttention
        }

        guard clientKind == .codexCLI,
              current.metadata["responseMode"] == "external_only",
              source.hasPrefix("rollout_pending_mcp")
                || source.hasPrefix("app_server_pending_mcp")
                || source.hasPrefix("guardian_review")
                || source == "codex_rollout_request_user_input"
        else {
            return false
        }

        return !nextPhase.needsAttention
    }

    func shouldPreserveCodexHookPermissionIngress(session: SessionState) -> Bool {
        guard session.provider == .codex,
              session.intervention?.metadata["source"] == "codex_hook_permission" else {
            return false
        }
        return true
    }

    func restoredCodexHookPermissionPhase(from intervention: SessionIntervention?) -> SessionPhase? {
        guard let intervention,
              intervention.kind == .approval,
              intervention.metadata["source"] == "codex_hook_permission" else {
            return nil
        }

        let toolUseId = pendingHookResponseToolUseId(for: intervention) ?? intervention.id
        let toolName = intervention.metadata["toolName"]
            ?? intervention.metadata["tool_name"]
            ?? intervention.title
        return .waitingForApproval(PermissionContext(
            toolUseId: toolUseId,
            toolName: toolName,
            toolInput: nil,
            receivedAt: Date()
        ))
    }

    func shouldPreserveActivePhaseFromStaleCodexRefresh(
        currentPhase: SessionPhase,
        incomingPhase: SessionPhase,
        currentLastActivity: Date?,
        incomingActivityAt: Date
    ) -> Bool {
        guard currentPhase.isActive else { return false }
        guard incomingPhase == .idle else { return false }
        guard let currentLastActivity else { return false }
        return incomingActivityAt < currentLastActivity
    }

    func resolveCodexIntervention(sessionId: String, nextPhase: SessionPhase = .processing) {
        let resolvedSessionId = resolveCodexSessionAlias(sessionId)
        guard var session = sessions[resolvedSessionId] else { return }
        session.intervention = nil
        session.phase = nextPhase
        session.lastActivity = Date()
        sessions[resolvedSessionId] = session
        publishState()
    }

    nonisolated static func projectName(for cwd: String, fallback: String) -> String {
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty ? fallback : name
    }

    nonisolated static func shouldAdoptHookWorkspace(current: String, incoming: String) -> Bool {
        let normalizedIncoming = normalizedPath(incoming)
        guard !normalizedIncoming.isEmpty, normalizedIncoming != "/" else {
            return false
        }

        let normalizedCurrent = normalizedPath(current)
        guard normalizedCurrent != normalizedIncoming else {
            return false
        }

        if isTopLevelClientConfigDirectory(normalizedIncoming),
           !normalizedCurrent.isEmpty,
           !isTopLevelClientConfigDirectory(normalizedCurrent) {
            return false
        }

        return true
    }

    nonisolated static func normalizedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }

        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    nonisolated static func isTopLevelClientConfigDirectory(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let knownClientDirectories: Set<String> = [
            ".claude",
            ".codebuddy",
            ".codex",
            ".cursor",
            ".gemini",
            ".kimi",
            ".openclaw",
            ".qoder",
            ".qwen",
            ".workbuddy"
        ]
        guard knownClientDirectories.contains(url.lastPathComponent) else {
            return false
        }

        return url.deletingLastPathComponent().path
            == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    }

    nonisolated static func normalizedHookMessage(_ message: String?) -> String? {
        SessionTextSanitizer.sanitizedDisplayText(message)
    }

    func persistedAssociation(for provider: SessionProvider, sessionId: String) -> PersistedSessionAssociation? {
        ensurePersistedAssociationsLoaded()
        return persistedAssociations[SessionAssociationStore.cacheKey(provider: provider, sessionId: sessionId)]
    }

    func applyQoderFallbackIntervention(to session: inout SessionState) async {
        guard session.clientInfo.brand == .qoder else { return }

        let fallbackSources: Set<String> = [
            "qoderConversationHistory",
            "qoderTranscriptIntent"
        ]
        let currentSource = session.intervention?.metadata["source"]

        if let currentSource, !fallbackSources.contains(currentSource) {
            return
        }

        let questionToolStatuses = session.chatItems.compactMap { item -> ToolStatus? in
            guard case .toolCall(let tool) = item.type else { return nil }
            let normalizedName = tool.name
                .lowercased()
                .replacingOccurrences(of: "_", with: "")
            guard normalizedName == "askuserquestion" else { return nil }
            return tool.status
        }
        let hasAnyQuestionTool = !questionToolStatuses.isEmpty
        let hasResolvedQuestionTool = questionToolStatuses.contains { status in
            switch status {
            case .success, .error, .interrupted:
                return true
            case .running, .waitingForApproval:
                return false
            }
        }

        if session.phase == .ended || hasResolvedQuestionTool {
            if currentSource.map({ fallbackSources.contains($0) }) == true {
                session.intervention = nil
            }
            return
        }

        let fallbackIntervention = await ConversationParser.shared.qoderFallbackIntervention(sessionId: session.sessionId)

        if let fallbackIntervention {
            session.intervention = mergedQoderQuestionIntervention(
                current: session.intervention,
                proposed: fallbackIntervention
            )
            session.phase = .waitingForInput
            session.lastActivity = Date()
            return
        }

        if !hasAnyQuestionTool, let transcriptFallbackIntervention = qoderTranscriptQuestionIntervention(for: session) {
            session.intervention = mergedQoderQuestionIntervention(
                current: session.intervention,
                proposed: transcriptFallbackIntervention
            )
            session.phase = .waitingForInput
            session.lastActivity = Date()
            return
        }

        guard currentSource.map({ fallbackSources.contains($0) }) == true else { return }

        session.intervention = nil
        if session.phase == .waitingForInput {
            session.phase = .processing
        }
    }

    func applyClaudeTranscriptQuestionFallback(to session: inout SessionState) {
        guard session.provider == .claude,
              (session.clientInfo.brand == .claude
                || session.clientInfo.normalizedForClaudeRouting().profileID == "qoder-cli"),
              session.ingress != .remoteBridge else { return }

        let fallbackSource = "claudeTranscriptQuestion"
        let currentSource = session.intervention?.metadata["source"]
        if let currentSource, currentSource != fallbackSource {
            return
        }

        guard let pendingQuestionTool = session.chatItems.reversed().compactMap({ item -> (id: String, tool: ToolCallItem)? in
            guard case .toolCall(let tool) = item.type else { return nil }
            let normalizedName = tool.name
                .lowercased()
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: "-", with: "")
            guard normalizedName == "askuserquestion" else { return nil }
            guard tool.status == .running || tool.status == .waitingForApproval else { return nil }
            return (item.id, tool)
        }).first else {
            if currentSource == fallbackSource {
                session.intervention = nil
                if session.phase == .waitingForInput {
                    session.phase = .processing
                }
            }
            return
        }

        guard let intervention = claudeTranscriptQuestionIntervention(
            toolUseId: pendingQuestionTool.id,
            tool: pendingQuestionTool.tool,
            session: session
        ) else {
            return
        }

        session.intervention = intervention
        session.phase = .waitingForInput
        session.lastActivity = Date()
    }

    func claudeTranscriptQuestionIntervention(
        toolUseId: String,
        tool: ToolCallItem,
        session: SessionState
    ) -> SessionIntervention? {
        // input field removed from ToolCallItem; cannot extract questions from inputPreview
        return nil
        guard let rawQuestions = tool.inputPreview.data(using: .utf8).flatMap({ _ in nil as String? }),
              let data = rawQuestions.data(using: .utf8),
              let questions = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !questions.isEmpty else {
            return nil
        }

        let parsedQuestions = questions.enumerated().compactMap { index, question -> SessionInterventionQuestion? in
            let prompt = (question["question"] as? String)
                ?? (question["prompt"] as? String)
                ?? (question["label"] as? String)
            guard let prompt, !prompt.isEmpty else { return nil }

            let objectOptions = (question["options"] as? [[String: Any]] ?? []).enumerated().compactMap { optionIndex, option -> SessionInterventionOption? in
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                return SessionInterventionOption(
                    id: option["id"] as? String ?? "\(index)-option-\(optionIndex)",
                    title: label,
                    detail: option["description"] as? String
                )
            }

            let normalizedOptions: [SessionInterventionOption]
            if !objectOptions.isEmpty {
                normalizedOptions = objectOptions
            } else if let stringOptions = question["options"] as? [String], !stringOptions.isEmpty {
                normalizedOptions = stringOptions.enumerated().map { optionIndex, label in
                    SessionInterventionOption(
                        id: "\(index)-option-\(optionIndex)",
                        title: label,
                        detail: nil
                    )
                }
            } else {
                normalizedOptions = []
            }
            let allowsOther = (question["isOther"] as? Bool)
                ?? (question["allowsOther"] as? Bool)
                ?? false

            return SessionInterventionQuestion(
                id: question["id"] as? String ?? prompt,
                header: question["header"] as? String ?? "\(index + 1).",
                prompt: prompt,
                detail: question["description"] as? String,
                options: normalizedOptions,
                allowsMultiple: question["isMultiple"] as? Bool
                    ?? question["allowsMultiple"] as? Bool
                    ?? question["multiSelect"] as? Bool
                    ?? question["multiple"] as? Bool
                    ?? false,
                allowsOther: allowsOther || session.clientInfo.supportsCustomAskUserQuestionInput,
                isSecret: question["isSecret"] as? Bool
                    ?? question["secret"] as? Bool
                    ?? false
            )
        }

        guard !parsedQuestions.isEmpty else { return nil }

        let actorName = session.interactionDisplayName
        let title = parsedQuestions.count == 1
            ? "\(actorName) 的提问"
            : "\(actorName) 的提问（\(parsedQuestions.count) 个问题）"
        let payload: [String: Any] = ["questions": questions]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let payloadJSON = String(data: payloadData, encoding: .utf8) else {
            return nil
        }

        return SessionIntervention(
            id: toolUseId,
            kind: .question,
            title: title,
            message: "\(actorName) 需要你补充回答，提交后会继续执行当前会话。",
            options: [],
            questions: parsedQuestions,
            supportsSessionScope: false,
            metadata: [
                "toolName": "AskUserQuestion",
                "toolInputJSON": payloadJSON,
                "originalToolUseId": toolUseId,
                "source": "claudeTranscriptQuestion"
            ]
        )
    }

    func qoderTranscriptQuestionIntervention(for session: SessionState) -> SessionIntervention? {
        guard let intent = latestQoderQuestionIntent(in: session) else {
            return nil
        }

        let likelyPromptedQuestionRequest = [
            session.firstUserMessage,
            session.lastMessageRole == "user" ? session.lastMessage : nil
        ]
        .compactMap { $0 }
        .contains { text in
            looksLikeQoderQuestionPromptRequest(text)
        }

        guard likelyPromptedQuestionRequest else { return nil }

        let title = intent.questionCount == 1
            ? "Qoder 的提问"
            : "Qoder 的提问（\(intent.questionCount) 个问题）"

        return SessionIntervention(
            id: "qoder-question-intent-\(session.sessionId)",
            kind: .question,
            title: title,
            message: "Qoder 似乎正在 IDE 内等待你的回答，请回到 Qoder 完成输入。Island 会继续保留提醒，直到会话继续推进。",
            options: [],
            questions: [],
            supportsSessionScope: false,
            metadata: [
                "responseMode": "external_only",
                "source": "qoderTranscriptIntent",
                "promptText": intent.text
            ]
        )
    }

    func latestQoderQuestionIntent(in session: SessionState) -> (text: String, questionCount: Int)? {
        for item in session.chatItems.reversed() {
            if case .assistant(let text) = item.type {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let questionCount = qoderQuestionIntentCount(in: trimmed) {
                    return (trimmed, questionCount)
                }
            }
        }

        guard session.lastMessageRole == "assistant",
              let lastMessage = session.lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
              let questionCount = qoderQuestionIntentCount(in: lastMessage) else {
            return nil
        }
        return (lastMessage, questionCount)
    }

    func qoderQuestionIntentCount(in text: String) -> Int? {
        let normalizedText = text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedText.isEmpty else { return nil }

        if normalizedText.contains("ask_user_question")
            || normalizedText.contains("问您一个问题")
            || normalizedText.contains("问你一个问题")
            || normalizedText.contains("需要您回答")
            || normalizedText.contains("需要你回答")
            || normalizedText.contains("ask you a question") {
            return 1
        }

        for pattern in [
            #"询问\s*(\d+)\s*个问题"#,
            #"问(?:您|你)\s*(\d+)\s*个问题"#,
            #"ask you\s*(\d+)\s*questions?"#
        ] {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: normalizedText,
                   range: NSRange(normalizedText.startIndex..., in: normalizedText)
               ),
               let range = Range(match.range(at: 1), in: normalizedText),
               let count = Int(normalizedText[range]),
               count > 0 {
                return count
            }
        }

        if normalizedText.contains("使用提问工具向您询问")
            || normalizedText.contains("使用提问工具向你询问")
            || normalizedText.contains("提问工具向您询问")
            || normalizedText.contains("提问工具向你询问") {
            return 1
        }

        return nil
    }

    func looksLikeQoderQuestionPromptRequest(_ text: String) -> Bool {
        let normalizedText = text.lowercased()
        if normalizedText.contains("问我一个问题")
            || normalizedText.contains("使用工具问我一个问题")
            || normalizedText.contains("ask me a question") {
            return true
        }

        for pattern in [
            #"问我\s*\d+\s*个问题"#,
            #"使用工具问我\s*\d+\s*个问题"#,
            #"ask me\s*\d+\s*questions?"#
        ] {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(
                   in: normalizedText,
                   range: NSRange(normalizedText.startIndex..., in: normalizedText)
               ) != nil {
                return true
            }
        }

        return false
    }

    func mergedQoderQuestionIntervention(
        current: SessionIntervention?,
        proposed: SessionIntervention
    ) -> SessionIntervention {
        if let current,
           current.kind == .question,
           current.awaitsExternalContinuation,
           current.questions.map(\.mergeSignature) == proposed.questions.map(\.mergeSignature) {
            return current
        }

        guard proposed.kind == .question,
              let current,
              current.kind == .question,
              let currentSource = current.metadata["source"],
              currentSource == "qoderTranscriptIntent" || currentSource == "qoderConversationHistory" else {
            return proposed
        }

        return SessionIntervention(
            id: current.id,
            kind: proposed.kind,
            title: proposed.title,
            message: proposed.message,
            options: proposed.options,
            questions: proposed.questions,
            supportsSessionScope: proposed.supportsSessionScope,
            metadata: proposed.metadata
        )
    }

    func ensurePersistedAssociationsLoaded() {
        guard !didLoadPersistedAssociations else { return }
        persistedAssociations = SessionAssociationStore.load()
        didLoadPersistedAssociations = true
    }

    func updatePersistedAssociationIfNeeded(from session: SessionState) -> Bool {
        ensurePersistedAssociationsLoaded()
        let key = SessionAssociationStore.cacheKey(provider: session.provider, sessionId: session.sessionId)
        let updatedAssociation = PersistedSessionAssociation(session: session)
        guard persistedAssociations[key] != updatedAssociation else {
            return false
        }

        persistedAssociations[key] = updatedAssociation
        return true
    }

    func scheduleAssociationSave() {
        let snapshot = persistedAssociations
        pendingAssociationSave?.cancel()
        pendingAssociationSave = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            SessionAssociationStore.save(snapshot)
        }
    }

    func removePersistedAssociation(provider: SessionProvider, sessionId: String) -> Bool {
        ensurePersistedAssociationsLoaded()
        let key = SessionAssociationStore.cacheKey(provider: provider, sessionId: sessionId)
        return persistedAssociations.removeValue(forKey: key) != nil
    }

    func resolveCodexSessionAlias(_ sessionId: String) -> String {
        var resolved = sessionId
        var visited: Set<String> = []

        while let next = codexSessionAliases[resolved], visited.insert(resolved).inserted {
            resolved = next
        }

        return resolved
    }

    func aliasCodexSession(_ previousSessionId: String, to currentSessionId: String) {
        guard previousSessionId != currentSessionId else { return }

        for (alias, target) in codexSessionAliases where target == previousSessionId {
            codexSessionAliases[alias] = currentSessionId
        }
        codexSessionAliases[previousSessionId] = currentSessionId
    }

    func clearCodexSessionAliases(for sessionId: String) {
        codexSessionAliases.removeValue(forKey: sessionId)
        codexSessionAliases = codexSessionAliases.filter { $0.value != sessionId }
    }

    func resolveOrAdoptCodexHookSession(_ event: HookEvent) -> String {
        let resolvedSessionId = resolveCodexSessionAlias(event.sessionId)
        guard resolvedSessionId == event.sessionId else {
            return resolvedSessionId
        }
        // A bare SessionStart has no durable identity yet.  Rebinding it to a
        // recent Codex thread can make auxiliary helper sessions, such as title
        // generation, mutate the visible user session before their prompt can be
        // filtered.
        guard event.event != "SessionStart" else {
            return event.sessionId
        }
        guard !sessions.keys.contains(event.sessionId) else {
            return event.sessionId
        }

        let candidateCwd = event.cwd.isEmpty ? "/" : event.cwd
        let candidate = SessionState(
            sessionId: event.sessionId,
            cwd: candidateCwd,
            projectName: Self.projectName(for: candidateCwd, fallback: "Codex"),
            provider: .codex,
            clientInfo: normalizedCodexClientInfo(
                restored: nil,
                incoming: event.clientInfo,
                sessionId: event.sessionId
            ),
            ingress: .hookBridge,
            latestHookMessage: Self.normalizedHookMessage(event.message),
            phase: event.sessionPhase,
            lastActivity: Date()
        )

        guard candidate.isLikelyTransientCodexContinuationPlaceholder else {
            return event.sessionId
        }

        guard let existingSession = sessions.values
            .filter({
                candidate.shouldRebindToExistingCodexThread(
                    comparedTo: $0,
                    maximumRecencyGap: codexContinuationMergeWindow
                )
            })
            .sorted(by: { $0.lastActivity > $1.lastActivity })
            .first else {
            return event.sessionId
        }

        aliasCodexSession(event.sessionId, to: existingSession.sessionId)
        Self.logger.notice(
            "Rebound Codex hook placeholder hookSession=\(event.sessionId, privacy: .public) existingSession=\(existingSession.sessionId, privacy: .public) cwd=\(candidateCwd, privacy: .public)"
        )
        return existingSession.sessionId
    }

    func resolveOrAdoptCodexSession(
        incomingSessionId: String,
        name: String?,
        preview: String?,
        cwd: String?,
        phase: SessionPhase,
        clientInfo: SessionClientInfo?,
        firstUserPrompt: String?,
        latestUserMessage: String?,
        latestOutput: String?,
        latestOutputRole: String?,
        activityAt: Date,
        ingress: SessionIngress
    ) -> String {
        let resolvedIncomingId = resolveCodexSessionAlias(incomingSessionId)
        guard resolvedIncomingId == incomingSessionId else {
            return resolvedIncomingId
        }
        guard !sessions.keys.contains(incomingSessionId) else {
            return incomingSessionId
        }
        guard ingress == .codexAppServer else {
            return incomingSessionId
        }

        let candidateCwd: String = {
            let trimmed = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "/" : trimmed
        }()
        let candidateClientInfo = normalizedCodexClientInfo(
            restored: nil,
            incoming: clientInfo,
            sessionId: incomingSessionId
        )
        let candidate = SessionState(
            sessionId: incomingSessionId,
            cwd: candidateCwd,
            projectName: Self.projectName(for: candidateCwd, fallback: name ?? "Codex"),
            provider: .codex,
            clientInfo: candidateClientInfo,
            ingress: ingress,
            sessionName: name,
            previewText: preview,
            phase: phase,
            firstUserPrompt: firstUserPrompt,
            latestUserMessage: latestUserMessage,
            latestOutput: latestOutput,
            latestOutputRole: latestOutputRole,
            lastActivity: activityAt
        )

        guard let existingSession = sessions.values
            .filter({
                candidate.shouldRebindToExistingCodexThread(
                    comparedTo: $0,
                    maximumRecencyGap: codexContinuationMergeWindow
                )
            })
            .sorted(by: { $0.lastActivity > $1.lastActivity })
            .first else {
            return incomingSessionId
        }

        migrateCodexSessionState(from: existingSession.sessionId, to: incomingSessionId)
        aliasCodexSession(existingSession.sessionId, to: incomingSessionId)
        Self.logger.notice(
            "Rebound Codex continuation oldSession=\(existingSession.sessionId, privacy: .public) newThread=\(incomingSessionId, privacy: .public) cwd=\(candidateCwd, privacy: .public)"
        )
        return incomingSessionId
    }

    func migrateCodexSessionState(from previousSessionId: String, to currentSessionId: String) {
        guard previousSessionId != currentSessionId,
              let previousSession = sessions.removeValue(forKey: previousSessionId),
              !sessions.keys.contains(currentSessionId) else {
            return
        }

        cancelPendingSync(sessionId: previousSessionId)
        cancelPendingCodexPlaceholderPrune(sessionId: previousSessionId)
        cancelPendingQoderConversationPoll(sessionId: previousSessionId)

        let migratedSession = SessionState(
            sessionId: currentSessionId,
            cwd: previousSession.cwd,
            projectName: previousSession.projectName,
            provider: previousSession.provider,
            clientInfo: previousSession.clientInfo,
            ingress: previousSession.ingress,
            sessionName: previousSession.sessionName,
            previewText: previousSession.previewText,
            latestHookMessage: previousSession.latestHookMessage,
            intervention: previousSession.intervention,
            pendingInterventions: previousSession.pendingInterventions,
            codexParentThreadId: previousSession.codexParentThreadId,
            codexSubagentDepth: previousSession.codexSubagentDepth,
            codexSubagentNickname: previousSession.codexSubagentNickname,
            codexSubagentRole: previousSession.codexSubagentRole,
            linkedParentSessionId: previousSession.linkedParentSessionId,
            linkedSubagentDisplayTitle: previousSession.linkedSubagentDisplayTitle,
            heuristicSubagentDisplayTitle: previousSession.heuristicSubagentDisplayTitle,
            pid: previousSession.pid,
            tty: previousSession.tty,
            isInTmux: previousSession.isInTmux,
            phase: previousSession.phase,
            chatItems: previousSession.chatItems,
            toolTracker: previousSession.toolTracker,
            completedErrorToolIDs: previousSession.completedErrorToolIDs,
            subagentState: previousSession.subagentState,
            firstUserPrompt: previousSession.firstUserPrompt,
            latestUserMessage: previousSession.latestUserMessage,
            latestOutput: previousSession.latestOutput,
            latestOutputRole: previousSession.latestOutputRole,
            needsClearReconciliation: previousSession.needsClearReconciliation,
            lastActivity: previousSession.lastActivity,
            createdAt: previousSession.createdAt
        )

        sessions[currentSessionId] = migratedSession
        _ = removePersistedAssociation(provider: .codex, sessionId: previousSessionId)
    }

    func runtimeClientInfo(for session: SessionState, tree: [Int: ProcessInfo]) async -> SessionClientInfo? {
        let resolvedTTY = session.tty?.trimmingCharacters(in: .whitespacesAndNewlines)
        let terminalPid =
            resolvedTTY.flatMap { ProcessTreeBuilder.shared.findTerminalPid(forTTY: $0, tree: tree) }
            ?? session.pid.flatMap { ProcessTreeBuilder.shared.findTerminalPid(forProcess: $0, tree: tree) }

        guard let terminalPid,
              let appIdentity = await runningApplicationIdentity(forProcess: terminalPid, tree: tree) else {
            return nil
        }

        let normalizedBundleIdentifier = TerminalAppRegistry.normalizedHostBundleIdentifier(for: appIdentity.bundleIdentifier)
        let appName = appIdentity.name
        let workspaceLaunchURL = SessionClientInfo.appLaunchURL(
            bundleIdentifier: normalizedBundleIdentifier,
            workspacePath: session.cwd
        )

        var runtimeInfo = SessionClientInfo(
            kind: session.clientInfo.kind,
            launchURL: workspaceLaunchURL,
            originator: appName,
            threadSource: TerminalAppRegistry.isIDEBundle(normalizedBundleIdentifier)
                ? (session.clientInfo.threadSource ?? "ide-terminal")
                : session.clientInfo.threadSource,
            terminalBundleIdentifier: normalizedBundleIdentifier
        )

        if session.provider == .codex,
           isStandaloneCodexHost(bundleIdentifier: normalizedBundleIdentifier, name: appName) {
            runtimeInfo = runtimeInfo.merged(with: SessionClientInfo(
                kind: .codexApp,
                name: appName,
                bundleIdentifier: normalizedBundleIdentifier,
                launchURL: SessionClientInfo.appLaunchURL(
                    bundleIdentifier: normalizedBundleIdentifier,
                    sessionId: session.sessionId,
                    workspacePath: session.cwd
                ),
                origin: session.clientInfo.origin ?? "desktop",
                originator: appName
            ))
        }

        return runtimeInfo
    }

    func enrichedGhosttyClientInfoIfNeeded(
        current: SessionClientInfo,
        event: HookEvent,
        workspacePath: String
    ) async -> SessionClientInfo? {
        // cmux is based on Ghostty, so we reuse the Ghostty enrichment logic
        guard current.terminalBundleIdentifier == "com.mitchellh.ghostty" || current.terminalBundleIdentifier == "com.cmuxterm.app",
              TerminalSessionFocuser.normalizedGhosttyTerminalIdentifier(current.terminalSessionIdentifier) == nil,
              shouldCaptureFrontmostGhosttyTerminalIdentifier(for: event) else {
            return nil
        }

        guard let snapshot = await TerminalSessionFocuser.shared.frontmostGhosttyTerminalSnapshot(),
              TerminalSessionFocuser.normalizedGhosttyTerminalIdentifier(snapshot.terminalSessionIdentifier) != nil,
              TerminalSessionFocuser.ghosttyWorkingDirectoryMatches(
                  snapshotWorkingDirectory: snapshot.workingDirectory,
                  workspacePath: workspacePath
              ) else {
            return nil
        }

        return SessionClientInfo(
            kind: current.kind,
            terminalSessionIdentifier: snapshot.terminalSessionIdentifier
        )
    }

    func shouldCaptureFrontmostGhosttyTerminalIdentifier(for event: HookEvent) -> Bool {
        switch event.event {
        case "SessionStart", "UserPromptSubmit":
            return true
        default:
            return false
        }
    }

    func normalizedClientInfo(
        _ clientInfo: SessionClientInfo,
        provider: SessionProvider,
        sessionId: String
    ) -> SessionClientInfo {
        switch provider {
        case .claude:
            return clientInfo.normalizedForClaudeRouting()
        case .codex:
            return clientInfo.normalizedForCodexRouting(sessionId: sessionId)
        case .copilot:
            return clientInfo
        case .kimi:
            return clientInfo
        case .gemini:
            return clientInfo
        }
    }

    func normalizedCodexClientInfo(
        restored: SessionClientInfo?,
        incoming: SessionClientInfo?,
        sessionId: String
    ) -> SessionClientInfo {
        let normalizedRestored = restored?.normalizedForCodexRouting(sessionId: sessionId)
        let normalizedIncoming = incoming?.normalizedForCodexRouting(sessionId: sessionId)
        let base: SessionClientInfo

        if normalizedIncoming?.kind == .codexCLI || normalizedRestored?.kind == .codexCLI {
            base = SessionClientInfo.codexCLI()
        } else {
            base = SessionClientInfo.codexApp(threadId: sessionId)
        }

        return base
            .merged(with: normalizedRestored ?? base)
            .merged(with: normalizedIncoming ?? base)
            .normalizedForCodexRouting(sessionId: sessionId)
    }

    func runningApplicationIdentity(
        forProcess pid: Int,
        tree: [Int: ProcessInfo]
    ) async -> (bundleIdentifier: String, name: String)? {
        var currentPid = pid
        var depth = 0

        while currentPid > 1 && depth < 20 {
            let lookupPid = currentPid
            if let identity = await MainActor.run(resultType: (bundleIdentifier: String, name: String)?.self, body: {
                guard let app = NSRunningApplication(processIdentifier: pid_t(lookupPid)),
                      let bundleIdentifier = app.bundleIdentifier else {
                    return nil
                }

                let normalizedBundleIdentifier = TerminalAppRegistry.normalizedHostBundleIdentifier(for: bundleIdentifier)
                let hostName = NSRunningApplication.runningApplications(withBundleIdentifier: normalizedBundleIdentifier)
                    .first?
                    .localizedName
                return (
                    bundleIdentifier: normalizedBundleIdentifier,
                    name: hostName ?? app.localizedName ?? bundleIdentifier
                )
            }) {
                return identity
            }

            guard let processInfo = tree[currentPid] else { break }
            currentPid = processInfo.ppid
            depth += 1
        }

        return nil
    }

    func isStandaloneCodexHost(bundleIdentifier: String, name: String) -> Bool {
        if TerminalAppRegistry.isTerminalBundle(bundleIdentifier) || TerminalAppRegistry.isIDEBundle(bundleIdentifier) {
            return false
        }

        let loweredBundle = bundleIdentifier.lowercased()
        let loweredName = name.lowercased()
        return loweredBundle.contains("codex") || loweredName.contains("codex")
    }

    func shouldDropIgnoredCodexAuxiliaryHookEvent(_ event: HookEvent) -> Bool {
        guard event.provider == .codex,
              ignoredCodexAuxiliaryHookSessionIds.contains(event.sessionId) else {
            return false
        }

        clearCodexSessionAliases(for: event.sessionId)
        removeIgnoredCodexPlaceholderIfNeeded(sessionId: event.sessionId)
        if event.event == "Stop" || event.event == "SessionEnd" {
            ignoredCodexAuxiliaryHookSessionIds.remove(event.sessionId)
        }
        Self.logger.notice(
            "Ignoring follow-up auxiliary Codex hook event session=\(event.sessionId.prefix(8), privacy: .public) event=\(event.event, privacy: .public)"
        )
        return true
    }

    func removeIgnoredCodexPlaceholderIfNeeded(sessionId: String) {
        guard let session = sessions[sessionId],
              isLikelyEmptyCodexPlaceholder(session) else {
            return
        }

        sessions.removeValue(forKey: sessionId)
        cancelPendingCodexPlaceholderPrune(sessionId: sessionId)
    }

    func shouldIgnoreCodexHookEvent(_ event: HookEvent, existingSession: SessionState?) -> Bool {
        guard event.provider == .codex else { return false }

        // Background Codex agents (ambient suggestions, state queries, safety filters)
        // run with cwd="/". They are internal system processes, not user coding sessions.
        if event.cwd == "/" {
            return true
        }

        guard event.clientInfo.sessionFilePath?.isEmpty != false else { return false }
        guard !event.expectsResponse else { return false }
        guard case .none = event.intervention else { return false }
        if let existingSession {
            guard isLikelyEmptyCodexPlaceholder(existingSession) else {
                return false
            }
        }
        guard let message = Self.normalizedHookMessage(event.message) else {
            return false
        }

        return CodexAuxiliaryHookFilter.isCodexTitleGenerationPrompt(message)
    }

    func shouldIgnoreClaudeAskUserQuestionPermissionRequest(_ event: HookEvent) -> Bool {
        guard event.provider == .claude,
              event.event == "PermissionRequest" else {
            return false
        }

        let normalizedClientInfo = event.clientInfo.normalizedForClaudeRouting()
        let profileID = normalizedClientInfo.profileID?.lowercased()
        if profileID == "qoder-cli"
            || profileID == "codebuddy-cli"
            || profileID == "qwen-code"
            || normalizedClientInfo.isQwenCodeClient {
            return false
        }

        let normalizedTool = event.tool?
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        let isQuestionTool = normalizedTool == "askuserquestion"
            || normalizedTool == "askfollowupquestion"
        guard isQuestionTool, event.toolInput?["questions"] != nil else {
            return false
        }

        let bundleIdentifier = (
            normalizedClientInfo.terminalBundleIdentifier
                ?? normalizedClientInfo.bundleIdentifier
        )?.lowercased()
        if profileID == "qoder"
            || bundleIdentifier == "com.qoder.ide" {
            return false
        }

        if profileID == "qoderwork"
            || bundleIdentifier == "com.qoder.work" {
            return true
        }

        return normalizedTool == "askuserquestion"
    }

    func updateCodexPlaceholderPrune(for session: SessionState) {
        if shouldPruneCodexHookPlaceholder(session) {
            scheduleCodexPlaceholderPrune(sessionId: session.sessionId)
        } else {
            cancelPendingCodexPlaceholderPrune(sessionId: session.sessionId)
        }
    }

    func scheduleCodexPlaceholderPrune(sessionId: String) {
        cancelPendingCodexPlaceholderPrune(sessionId: sessionId)
        guard let delayNs = codexPlaceholderPruneDelayNs(for: sessions[sessionId]) else {
            return
        }
        pendingCodexPlaceholderPrunes[sessionId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            await self?.pruneCodexHookPlaceholderIfNeeded(sessionId: sessionId)
        }
    }

    func cancelPendingCodexPlaceholderPrune(sessionId: String) {
        pendingCodexPlaceholderPrunes[sessionId]?.cancel()
        pendingCodexPlaceholderPrunes.removeValue(forKey: sessionId)
    }

    func pruneCodexHookPlaceholderIfNeeded(sessionId: String) async {
        pendingCodexPlaceholderPrunes.removeValue(forKey: sessionId)
        guard let session = sessions[sessionId], shouldPruneCodexHookPlaceholder(session) else {
            return
        }

        Self.logger.notice(
            "Pruning stale Codex placeholder session=\(sessionId, privacy: .public) phase=\(session.phase.description, privacy: .public)"
        )
        sessions.removeValue(forKey: sessionId)
        clearCodexSessionAliases(for: sessionId)
        cancelPendingSync(sessionId: sessionId)
        publishState()
    }

    func pruneExpiredCodexHookPlaceholders(referenceDate: Date) -> [String] {
        let expiredSessionIDs = sessions.values.compactMap { session -> String? in
            guard shouldPruneCodexHookPlaceholder(session) else { return nil }
            guard isCodexHookPlaceholderExpired(session, referenceDate: referenceDate) else { return nil }
            return session.sessionId
        }

        guard !expiredSessionIDs.isEmpty else { return [] }
        for sessionId in expiredSessionIDs {
            Self.logger.notice(
                "Pruning expired Codex placeholder during publish session=\(sessionId, privacy: .public)"
            )
            sessions.removeValue(forKey: sessionId)
            clearCodexSessionAliases(for: sessionId)
            cancelPendingSync(sessionId: sessionId)
            cancelPendingCodexPlaceholderPrune(sessionId: sessionId)
        }
        return expiredSessionIDs
    }

    func shouldPruneCodexHookPlaceholder(_ session: SessionState) -> Bool {
        codexPlaceholderPruneDelayNs(for: session) != nil
    }

    func isCodexHookPlaceholderExpired(_ session: SessionState, referenceDate: Date) -> Bool {
        let anchor = max(session.lastActivity, session.createdAt)
        guard let delayNs = codexPlaceholderPruneDelayNs(for: session) else { return false }
        let expirationInterval = TimeInterval(delayNs) / 1_000_000_000
        return referenceDate.timeIntervalSince(anchor) >= expirationInterval
    }

    func codexPlaceholderPruneDelayNs(for session: SessionState?) -> UInt64? {
        guard let session, session.provider == .codex, isLikelyEmptyCodexPlaceholder(session) else {
            return nil
        }

        switch session.ingress {
        case .hookBridge:
            return codexHookPlaceholderPruneDelayNs
        case .remoteBridge:
            return codexHookPlaceholderPruneDelayNs
        case .codexAppServer:
            return codexAppServerPlaceholderPruneDelayNs
        case .nativeRuntime, .desktopAppMonitor:
            return codexAppServerPlaceholderPruneDelayNs
        }
    }

    func isLikelyEmptyCodexPlaceholder(_ session: SessionState) -> Bool {
        guard session.provider == .codex else { return false }
        guard session.phase == .idle || session.phase == .ended || session.phase == .processing else { return false }
        return session.isLikelyEmptyCodexPlaceholderForUI
            || session.isLikelyTransientCodexContinuationPlaceholder
    }
}
