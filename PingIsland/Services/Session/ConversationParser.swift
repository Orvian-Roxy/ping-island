//
//  ConversationParser.swift
//  PingIsland
//
//  Parses Claude JSONL conversation files to extract summary and last message
//  Optimized for incremental parsing - only reads new lines since last sync
//

import Foundation
import os.log

struct ConversationInfo: Equatable, Sendable {
    let summary: String?
    let lastMessage: String?
    let lastMessageRole: String?  // "user", "assistant", or "tool"
    let lastToolName: String?  // Tool name if lastMessageRole is "tool"
    let firstUserMessage: String?  // Fallback title when no summary
    let latestUserMessage: String?  // Most recent user message (may not be lastMessage)
    let lastUserMessageDate: Date?  // Timestamp of last user message (for stable sorting)

    static let empty = ConversationInfo(
        summary: nil, lastMessage: nil, lastMessageRole: nil, lastToolName: nil,
        firstUserMessage: nil, latestUserMessage: nil, lastUserMessageDate: nil
    )
}

actor ConversationParser {
    static let shared = ConversationParser()

    struct QoderSubagentPresentation: Equatable, Sendable {
        let displayTitle: String
    }

    /// Logger for conversation parser (nonisolated static for cross-context access)
    nonisolated static let logger = AppLogger.logger(category: "Parser")

    private enum TranscriptFormat {
        case claudeLike
        case openClaw
        case codeBuddyHistory
    }

    private nonisolated static let codeBuddyQuestionToolNames: Set<String> = [
        "askuserquestion",
        "askfollowupquestion"
    ]


    private static func contentBlocks(in message: [String: Any]) -> [[String: Any]] {
        if let text = message["content"] as? String {
            return [["type": "text", "text": text]]
        }

        if let contentArray = message["content"] as? [[String: Any]] {
            return contentArray
        }

        return []
    }

    private static func isDisplayableText(_ text: String) -> Bool {
        !text.hasPrefix("<command-name>")
            && !text.hasPrefix("<local-command")
            && !text.hasPrefix("Caveat:")
    }

    /// Truncate message for display
    private static func truncateMessage(_ message: String?, maxLength: Int = 80) -> String? {
        guard let msg = message else { return nil }
        let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        if cleaned.count > maxLength {
            return String(cleaned.prefix(maxLength - 3)) + "..."
        }
        return cleaned
    }

    /// Build session file path
    static func sessionFilePath(sessionId: String, cwd: String, explicitFilePath: String? = nil) -> String {
        if let explicitFilePath, !explicitFilePath.isEmpty {
            if FileManager.default.fileExists(atPath: explicitFilePath) {
                return explicitFilePath
            }

            if let fallbackOpenClawPath = latestOpenClawSessionFilePath(preferredPath: explicitFilePath) {
                return fallbackOpenClawPath
            }

            return explicitFilePath
        }

        let projectDir = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
        let qoderPath = NSHomeDirectory() + "/.qoder/projects/" + projectDir + "/transcript/" + sessionId + ".jsonl"
        if FileManager.default.fileExists(atPath: qoderPath) {
            return qoderPath
        }

        let qoderWorkPath = NSHomeDirectory() + "/.qoderwork/projects/" + projectDir + "/" + sessionId + ".jsonl"
        if FileManager.default.fileExists(atPath: qoderWorkPath) {
            return qoderWorkPath
        }

        let claudePath = NSHomeDirectory() + "/.claude/projects/" + projectDir + "/" + sessionId + ".jsonl"
        if FileManager.default.fileExists(atPath: claudePath) {
            return claudePath
        }

        if let fallbackOpenClawPath = latestOpenClawSessionFilePath(preferredPath: nil) {
            return fallbackOpenClawPath
        }

        return claudePath
    }

    private static func latestOpenClawSessionFilePath(preferredPath: String?) -> String? {
        let fileManager = FileManager.default
        let sessionsDirectory: URL = {
            if let preferredPath {
                return URL(fileURLWithPath: preferredPath).deletingLastPathComponent()
            }
            return fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(".openclaw/agents/main/sessions", isDirectory: true)
        }()

        guard let enumerator = fileManager.enumerator(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var newestURL: URL?
        var newestDate = Date.distantPast

        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "jsonl" else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let modifiedAt = values?.contentModificationDate ?? Date.distantPast
            if newestURL == nil || modifiedAt > newestDate {
                newestURL = fileURL
                newestDate = modifiedAt
            }
        }

        return newestURL?.path
    }

    private static func transcriptFormat(for filePath: String) -> TranscriptFormat {
        if filePath.contains("/.openclaw/agents/") {
            return .openClaw
        }

        if filePath.hasSuffix("/index.json") || URL(fileURLWithPath: filePath).lastPathComponent == "index.json" {
            return .codeBuddyHistory
        }

        return .claudeLike
    }

    private static func serializedJSONString(from object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    /// Read only the tail of a file (last `maxBytes` bytes) to avoid loading large files fully.
    /// For JSONL files, the latest state is always at the end.
    private static func readTailOfFile(_ path: String, maxBytes: Int = 512_000) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }

        let offset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readDataToEndOfFile() else { return nil }

        var content = String(data: data, encoding: .utf8) ?? ""

        // If we skipped the beginning, drop the first partial line
        if offset > 0, let firstNewline = content.firstIndex(of: "\n") {
            content = String(content[content.index(after: firstNewline)...])
        }

        return content
    }

    func qoderFallbackIntervention(sessionId: String) -> SessionIntervention? {
        guard let historyPath = Self.qoderConversationHistoryPath(sessionId: sessionId),
              let content = Self.readTailOfFile(historyPath) else {
            return nil
        }

        return Self.parseQoderConversationHistory(content)
    }

    func qoderFallbackSubagentPresentation(
        sessionId: String,
        cwd: String,
        explicitFilePath: String? = nil
    ) -> QoderSubagentPresentation? {
        let sessionFile = Self.sessionFilePath(sessionId: sessionId, cwd: cwd, explicitFilePath: explicitFilePath)
        guard Self.transcriptFormat(for: sessionFile) == .claudeLike,
              let content = Self.readTailOfFile(sessionFile, maxBytes: 256_000) else {
            return nil
        }

        return Self.parseQoderSubagentPresentation(content)
    }

    func pendingCodeBuddyCLIQuestionIntervention(
        sessionId: String,
        cwd: String,
        explicitFilePath: String? = nil,
        actorName: String,
        responseToolUseId: String?
    ) -> SessionIntervention? {
        let sessionFile = Self.sessionFilePath(sessionId: sessionId, cwd: cwd, explicitFilePath: explicitFilePath)
        guard Self.transcriptFormat(for: sessionFile) == .claudeLike,
              let content = Self.readTailOfFile(sessionFile) else {
            return nil
        }

        return Self.parsePendingCodeBuddyCLIQuestionIntervention(
            content,
            sessionId: sessionId,
            actorName: actorName,
            responseToolUseId: responseToolUseId
        )
    }

    private struct PendingCodeBuddyCLIQuestion {
        let callId: String
        let toolName: String
        let arguments: [String: Any]
        let argumentsJSON: String
    }

    private static func parsePendingCodeBuddyCLIQuestionIntervention(
        _ content: String,
        sessionId: String,
        actorName: String,
        responseToolUseId: String?
    ) -> SessionIntervention? {
        var pending: PendingCodeBuddyCLIQuestion?
        var completedCallIds: Set<String> = []

        for line in content.components(separatedBy: .newlines) {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String else {
                continue
            }

            let normalizedType = type
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            if normalizedType == "function_call",
               let toolName = json["name"] as? String,
               codeBuddyQuestionToolNames.contains(normalizedToolName(toolName)),
               let callId = nonEmpty(json["callId"] as? String)
                    ?? nonEmpty(json["call_id"] as? String)
                    ?? nonEmpty(json["id"] as? String),
               let arguments = decodedJSONObject(from: json["arguments"]),
               let questions = decodedQuestions(from: arguments["questions"]),
               !questions.isEmpty,
               let argumentsJSON = serializedJSONString(from: arguments) {
                pending = PendingCodeBuddyCLIQuestion(
                    callId: callId,
                    toolName: toolName,
                    arguments: arguments,
                    argumentsJSON: argumentsJSON
                )
                continue
            }

            if isCodeBuddyCLIResultType(normalizedType),
               let callId = resultCallId(from: json) {
                completedCallIds.insert(callId)
                if pending?.callId == callId {
                    pending = nil
                }
            }
        }

        guard let pending,
              !completedCallIds.contains(pending.callId),
              let questions = decodedQuestions(from: pending.arguments["questions"]) else {
            return nil
        }

        let parsedQuestions = questions.enumerated().compactMap { index, question -> SessionInterventionQuestion? in
            codeBuddyCLIInterventionQuestion(from: question, index: index)
        }
        guard !parsedQuestions.isEmpty else { return nil }

        let title = parsedQuestions.count == 1
            ? "\(actorName) 的提问"
            : "\(actorName) 的提问（\(parsedQuestions.count) 个问题）"
        var metadata: [String: String] = [
            "source": "codebuddy_cli_transcript",
            "toolName": pending.toolName,
            "toolInputJSON": pending.argumentsJSON,
            "transcriptCallId": pending.callId
        ]
        if let responseToolUseId, !responseToolUseId.isEmpty {
            metadata["originalToolUseId"] = responseToolUseId
        } else {
            metadata["originalToolUseId"] = pending.callId
        }

        return SessionIntervention(
            id: responseToolUseId ?? pending.callId,
            kind: .question,
            title: title,
            message: "\(actorName) 需要你补充回答，提交后会继续执行当前会话。",
            options: [],
            questions: parsedQuestions,
            supportsSessionScope: false,
            metadata: metadata
        )
    }

    private static func codeBuddyCLIInterventionQuestion(
        from question: [String: Any],
        index: Int
    ) -> SessionInterventionQuestion? {
        let prompt = (question["question"] as? String)
            ?? (question["prompt"] as? String)
            ?? (question["label"] as? String)
        guard let prompt, !prompt.isEmpty else { return nil }

        let objectOptions = (question["options"] as? [[String: Any]] ?? []).enumerated().compactMap { entry -> SessionInterventionOption? in
            let (optionIndex, option) = entry
            guard let label = option["label"] as? String, !label.isEmpty else { return nil }
            return SessionInterventionOption(
                id: option["id"] as? String ?? "\(index)-option-\(optionIndex)",
                title: label,
                detail: option["description"] as? String
            )
        }

        let options: [SessionInterventionOption]
        if !objectOptions.isEmpty {
            options = objectOptions
        } else if let stringOptions = question["options"] as? [String], !stringOptions.isEmpty {
            options = stringOptions.enumerated().map { optionIndex, label in
                SessionInterventionOption(
                    id: "\(index)-option-\(optionIndex)",
                    title: label,
                    detail: nil
                )
            }
        } else {
            options = []
        }

        return SessionInterventionQuestion(
            id: question["id"] as? String ?? prompt,
            header: question["header"] as? String ?? "\(index + 1).",
            prompt: prompt,
            detail: question["description"] as? String,
            options: options,
            allowsMultiple: question["isMultiple"] as? Bool
                ?? question["allowsMultiple"] as? Bool
                ?? question["multiSelect"] as? Bool
                ?? question["multiple"] as? Bool
                ?? false,
            allowsOther: true,
            isSecret: question["isSecret"] as? Bool
                ?? question["secret"] as? Bool
                ?? false
        )
    }

    private static func decodedJSONObject(from rawValue: Any?) -> [String: Any]? {
        if let dictionary = rawValue as? [String: Any] {
            return dictionary
        }

        guard let string = rawValue as? String,
              let data = string.data(using: .utf8),
              let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        return dictionary
    }

    private static func decodedQuestions(from rawValue: Any?) -> [[String: Any]]? {
        if let questions = rawValue as? [[String: Any]], !questions.isEmpty {
            return questions
        }
        if let question = rawValue as? [String: Any] {
            return [question]
        }
        guard let string = rawValue as? String,
              let data = string.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        if let questions = json as? [[String: Any]], !questions.isEmpty {
            return questions
        }
        if let question = json as? [String: Any] {
            return [question]
        }
        return nil
    }

    private static func isCodeBuddyCLIResultType(_ normalizedType: String) -> Bool {
        normalizedType == "function_call_output"
            || normalizedType == "function_result"
            || normalizedType == "tool_result"
            || normalizedType == "tool-result"
            || (normalizedType.contains("function") && (normalizedType.contains("output") || normalizedType.contains("result")))
            || (normalizedType.contains("tool") && normalizedType.contains("result"))
    }

    private static func resultCallId(from json: [String: Any]) -> String? {
        nonEmpty(json["callId"] as? String)
            ?? nonEmpty(json["call_id"] as? String)
            ?? nonEmpty(json["toolCallId"] as? String)
            ?? nonEmpty(json["tool_call_id"] as? String)
            ?? nonEmpty(json["toolUseId"] as? String)
            ?? nonEmpty(json["tool_use_id"] as? String)
            ?? nonEmpty(json["id"] as? String)
    }

    private static func normalizedToolName(_ toolName: String) -> String {
        toolName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func qoderConversationHistoryPath(sessionId: String) -> String? {
        let shortSessionId = String(sessionId.prefix(8))
        let rootURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".qoder/cache/projects", isDirectory: true)

        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var newestMatch: URL?
        var newestDate = Date.distantPast

        for case let fileURL as URL in enumerator {
            guard fileURL.lastPathComponent == "\(shortSessionId).txt",
                  fileURL.path.contains("/conversation-history/") else {
                continue
            }

            let modifiedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? Date.distantPast
            if newestMatch == nil || modifiedAt > newestDate {
                newestMatch = fileURL
                newestDate = modifiedAt
            }
        }

        return newestMatch?.path
    }

    private static func parseQoderConversationHistory(_ content: String) -> SessionIntervention? {
        struct RequestSection {
            let requestId: String
            let lines: [String]
        }

        let allLines = content.components(separatedBy: .newlines)
        var sections: [RequestSection] = []
        var currentRequestId: String?
        var currentLines: [String] = []

        for line in allLines {
            if line.hasPrefix("--- Request: "), line.hasSuffix(" ---") {
                if let currentRequestId {
                    sections.append(RequestSection(requestId: currentRequestId, lines: currentLines))
                }

                let requestId = line
                    .replacingOccurrences(of: "--- Request: ", with: "")
                    .replacingOccurrences(of: " ---", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                currentRequestId = requestId
                currentLines = []
                continue
            }

            if currentRequestId != nil {
                currentLines.append(line)
            }
        }

        if let currentRequestId {
            sections.append(RequestSection(requestId: currentRequestId, lines: currentLines))
        }

        guard let latestSection = sections.last else {
            return nil
        }

        let trimmedLines = latestSection.lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let lastAskIndex = trimmedLines.lastIndex(of: "[Tool call] ask_user_question") else {
            return nil
        }

        let trailingLines = Array(trimmedLines.dropFirst(lastAskIndex + 1))
        let hasResolvedAskUserQuestion = trailingLines.contains("[Tool result] ask_user_question")
        guard !hasResolvedAskUserQuestion else {
            return nil
        }

        let questionCount = trailingLines
            .compactMap { line -> Int? in
                guard line.hasPrefix("questions: ["),
                      let start = line.firstIndex(of: "["),
                      let end = line[start...].firstIndex(of: " ") else {
                    return nil
                }
                return Int(line[line.index(after: start)..<end])
            }
            .first ?? 1

        let title = questionCount == 1
            ? "Qoder 的提问"
            : "Qoder 的提问（\(questionCount) 个问题）"

        return SessionIntervention(
            id: "qoder-question-\(latestSection.requestId)",
            kind: .question,
            title: title,
            message: "Qoder 已在 IDE 内弹出问题，请回到 Qoder 完成回答。Island 会继续保留提醒，直到会话继续推进。",
            options: [],
            questions: [],
            supportsSessionScope: false,
            metadata: [
                "responseMode": "external_only",
                "source": "qoderConversationHistory",
                "requestId": latestSection.requestId
            ]
        )
    }

    private static func parseQoderSubagentPresentation(_ content: String) -> QoderSubagentPresentation? {
        enum FirstMeaningfulContent {
            case displayableText
            case toolUse(name: String, input: [String: Any]?)
        }

        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        var sawSessionMeta = false
        var sawDisplayableConversationText = false
        var firstMeaningfulContent: FirstMeaningfulContent?

        for line in lines {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            let type = json["type"] as? String
            if type == "session_meta" {
                sawSessionMeta = true
                break
            }

            guard let message = json["message"] as? [String: Any] else { continue }
            for block in contentBlocks(in: message) {
                let blockType = block["type"] as? String

                if blockType == "tool_use" {
                    let toolName = block["name"] as? String ?? "Tool"
                    let toolInput = block["input"] as? [String: Any]
                    if firstMeaningfulContent == nil {
                        firstMeaningfulContent = .toolUse(name: toolName, input: toolInput)
                    }
                    continue
                }

                guard blockType == "text",
                      let text = block["text"] as? String,
                      let sanitizedText = SessionTextSanitizer.sanitizedDisplayText(text),
                      isDisplayableText(sanitizedText) else {
                    continue
                }

                sawDisplayableConversationText = true
                if firstMeaningfulContent == nil {
                    firstMeaningfulContent = .displayableText
                }
            }
        }

        guard !sawSessionMeta, !sawDisplayableConversationText else { return nil }
        guard case .toolUse(let toolName, let toolInput)? = firstMeaningfulContent else { return nil }
        guard toolName.caseInsensitiveCompare("Agent") != .orderedSame else { return nil }
        guard let title = qoderFallbackSubagentTitle(toolName: toolName, input: toolInput) else { return nil }

        return QoderSubagentPresentation(displayTitle: title)
    }

    private static func qoderFallbackSubagentTitle(toolName: String, input: [String: Any]?) -> String? {
        let normalizedToolName = toolName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedToolName.isEmpty else { return nil }

        let inputSummary = formattedToolSummaryInput(input)
        if let inputSummary, !inputSummary.isEmpty {
            return "Agent · \(humanizedToolName(normalizedToolName)) \(inputSummary)"
        }

        return "Agent · \(humanizedToolName(normalizedToolName))"
    }

    private static func humanizedToolName(_ toolName: String) -> String {
        toolName
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { word in
                guard let first = word.first else { return "" }
                return first.uppercased() + word.dropFirst().lowercased()
            }
            .joined(separator: " ")
    }

    private static func formattedToolSummaryInput(_ input: [String: Any]?) -> String? {
        guard let input else { return nil }

        let preferredPathKeys = [
            "file_path",
            "path",
            "target_file",
            "relative_workspace_path",
            "relative_path"
        ]
        for key in preferredPathKeys {
            if let path = input[key] as? String, !path.isEmpty {
                return URL(fileURLWithPath: path).lastPathComponent
            }
        }

        let preferredStringKeys = [
            "description",
            "command",
            "pattern",
            "query",
            "url",
            "prompt"
        ]
        for key in preferredStringKeys {
            if let value = input[key] as? String,
               let sanitizedValue = SessionTextSanitizer.sanitizedDisplayText(value),
               !sanitizedValue.isEmpty {
                return truncateMessage(sanitizedValue, maxLength: 48)
            }
        }

        for (_, value) in input {
            if let value = value as? String,
               let sanitizedValue = SessionTextSanitizer.sanitizedDisplayText(value),
               !sanitizedValue.isEmpty {
                return truncateMessage(sanitizedValue, maxLength: 48)
            }
        }

        return nil
    }


    // MARK: - Subagent Tools Parsing
}

/// Info about a subagent tool call parsed from JSONL
struct SubagentToolInfo: Sendable {
    let id: String
    let name: String
    let input: [String: String]
    let isCompleted: Bool
    let timestamp: String?
}

extension ConversationParser {
    /// Parse subagent tools from an agent JSONL file (static, synchronous version)
    nonisolated static func parseSubagentToolsSync(agentId: String, cwd: String) -> [SubagentToolInfo] {
        guard !agentId.isEmpty else { return [] }

        let projectDir = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
        let agentFile = NSHomeDirectory() + "/.claude/projects/" + projectDir + "/agent-" + agentId + ".jsonl"

        guard FileManager.default.fileExists(atPath: agentFile),
              let attrs = try? FileManager.default.attributesOfItem(atPath: agentFile),
              let fileSize = attrs[.size] as? Int, fileSize < 2_000_000,
              let content = try? String(contentsOfFile: agentFile, encoding: .utf8) else {
            return []
        }

        var tools: [SubagentToolInfo] = []
        var seenToolIds: Set<String> = []
        var completedToolIds: Set<String> = []

        let lines = content.components(separatedBy: "\n")

        for line in lines where !line.isEmpty {
            if line.contains("\"tool_result\""),
               let lineData = line.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
               let messageDict = json["message"] as? [String: Any],
               let contentArray = messageDict["content"] as? [[String: Any]] {
                for block in contentArray {
                    if block["type"] as? String == "tool_result",
                       let toolUseId = block["tool_use_id"] as? String {
                        completedToolIds.insert(toolUseId)
                    }
                }
            }
        }

        for line in lines where !line.isEmpty {
            guard line.contains("\"tool_use\""),
                  let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let messageDict = json["message"] as? [String: Any],
                  let contentArray = messageDict["content"] as? [[String: Any]] else {
                continue
            }

            for block in contentArray {
                guard block["type"] as? String == "tool_use",
                      let toolId = block["id"] as? String,
                      let toolName = block["name"] as? String,
                      !seenToolIds.contains(toolId) else {
                    continue
                }

                seenToolIds.insert(toolId)

                var input: [String: String] = [:]
                if let inputDict = block["input"] as? [String: Any] {
                    for (key, value) in inputDict {
                        if let strValue = value as? String {
                            input[key] = strValue
                        } else if let intValue = value as? Int {
                            input[key] = String(intValue)
                        } else if let boolValue = value as? Bool {
                            input[key] = boolValue ? "true" : "false"
                        }
                    }
                }

                let isCompleted = completedToolIds.contains(toolId)
                let timestamp = json["timestamp"] as? String

                tools.append(SubagentToolInfo(
                    id: toolId,
                    name: toolName,
                    input: input,
                    isCompleted: isCompleted,
                    timestamp: timestamp
                ))
            }
        }

        return tools
    }
}
