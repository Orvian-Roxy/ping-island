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
    nonisolated static let logger = Logger(subsystem: "com.wudanwu.pingisland", category: "Parser")

    /// Cache of parsed conversation info, keyed by session file path
    private var cache: [String: CachedInfo] = [:]

    private static let maxCacheSize = 50

    /// Evict oldest cache entries when exceeding max size
    private func evictCacheIfNeeded() {
        guard cache.count > Self.maxCacheSize else { return }
        let excess = cache.count - Self.maxCacheSize
        for key in cache.keys.prefix(excess) {
            cache.removeValue(forKey: key)
        }
    }

    private var incrementalState: [String: IncrementalParseState] = [:]

    private struct CachedInfo {
        let modificationDate: Date
        let info: ConversationInfo
    }

    /// State for incremental JSONL parsing
    private struct IncrementalParseState {
        var lastFileOffset: UInt64 = 0
        var seenToolIds: Set<String> = []
        var toolIdToName: [String: String] = [:]  // Map tool_use_id to tool name
        var completedToolIds: Set<String> = []  // Tools that have received results
        var lastClearOffset: UInt64 = 0  // Offset of last /clear command (0 = none or at start)
        var clearPending: Bool = false  // True if a /clear was just detected
        var summaryText: String? = nil  // Summary from "type":"summary" lines
        var lastUserRole: String? = nil  // lastMessageRole tracking
        var lastUserText: String? = nil  // lastMessage text
        var latestUserText: String? = nil  // latestUserMessage (most recent user message)
        var firstUserText: String? = nil  // firstUserMessage
        var lastUserDate: Date? = nil  // lastUserMessageDate
        var lastToolName: String? = nil  // lastToolName
    }

    private enum TranscriptFormat {
        case claudeLike
        case openClaw
        case codeBuddyHistory
    }

    private nonisolated static let codeBuddyQuestionToolNames: Set<String> = [
        "askuserquestion",
        "askfollowupquestion"
    ]


    /// Parse a JSONL file to extract conversation info
    /// Uses caching based on file modification time
    func parse(sessionId: String, cwd: String, explicitFilePath: String? = nil) -> ConversationInfo {
        let sessionFile = Self.sessionFilePath(sessionId: sessionId, cwd: cwd, explicitFilePath: explicitFilePath)
        let transcriptFormat = Self.transcriptFormat(for: sessionFile)

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sessionFile),
              let attrs = try? fileManager.attributesOfItem(atPath: sessionFile),
              let modDate = attrs[.modificationDate] as? Date else {
            return ConversationInfo(summary: nil, lastMessage: nil, lastMessageRole: nil, lastToolName: nil, firstUserMessage: nil, latestUserMessage: nil, lastUserMessageDate: nil)
        }

        if let cached = cache[sessionFile], cached.modificationDate == modDate {
            return cached.info
        }

        guard let data = fileManager.contents(atPath: sessionFile),
              let content = String(data: data, encoding: .utf8) else {
            return ConversationInfo(summary: nil, lastMessage: nil, lastMessageRole: nil, lastToolName: nil, firstUserMessage: nil, latestUserMessage: nil, lastUserMessageDate: nil)
        }

        let info = switch transcriptFormat {
        case .claudeLike:
            parseContent(content)
        case .openClaw:
            parseOpenClawContent(content)
        case .codeBuddyHistory:
            parseCodeBuddyHistory(filePath: sessionFile)
        }
        cache[sessionFile] = CachedInfo(modificationDate: modDate, info: info)
        evictCacheIfNeeded()

        return info
    }

    /// Parse JSONL content
    private func parseContent(_ content: String) -> ConversationInfo {
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }

        var summary: String?
        var lastMessage: String?
        var lastMessageRole: String?
        var lastToolName: String?
        var firstUserMessage: String?
        var lastUserMessageDate: Date?

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        for line in lines {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            let type = json["type"] as? String
            let isMeta = json["isMeta"] as? Bool ?? false

            if type == "user" && !isMeta {
                if let message = json["message"] as? [String: Any],
                   let msgContent = Self.firstDisplayText(in: message) {
                    firstUserMessage = Self.truncateMessage(msgContent, maxLength: SessionState.maxFirstPromptLength)
                    break
                }
            }
        }

        var foundLastUserMessage = false
        for line in lines.reversed() {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            let type = json["type"] as? String

            if lastMessage == nil {
                if type == "user" || type == "assistant" {
                    let isMeta = json["isMeta"] as? Bool ?? false
                    if !isMeta, let message = json["message"] as? [String: Any] {
                        for block in Self.contentBlocks(in: message).reversed() {
                            let blockType = block["type"] as? String
                            if blockType == "tool_use" {
                                let toolName = block["name"] as? String ?? "Tool"
                                let toolInput = Self.formatToolInput(block["input"] as? [String: Any], toolName: toolName)
                                lastMessage = toolInput
                                lastMessageRole = "tool"
                                lastToolName = toolName
                                break
                            } else if blockType == "text",
                                      let text = block["text"] as? String,
                                      let sanitizedText = SessionTextSanitizer.sanitizedDisplayText(text),
                                      Self.isDisplayableText(sanitizedText),
                                      !sanitizedText.hasPrefix("[Request interrupted by user") {
                                lastMessage = sanitizedText
                                lastMessageRole = type
                                break
                            }
                        }
                    }
                }
            }

            if !foundLastUserMessage && type == "user" {
                let isMeta = json["isMeta"] as? Bool ?? false
                if !isMeta, let message = json["message"] as? [String: Any] {
                    if Self.firstDisplayText(in: message) != nil {
                        if let timestampStr = json["timestamp"] as? String {
                            lastUserMessageDate = formatter.date(from: timestampStr)
                        }
                        foundLastUserMessage = true
                    }
                }
            }

            if summary == nil, type == "summary", let summaryText = json["summary"] as? String {
                summary = summaryText
            }

            if summary != nil && lastMessage != nil && foundLastUserMessage {
                break
            }
        }

        // Also extract latest user message from full parse
        var latestUserMessage: String?
        for line in lines.reversed() {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  json["type"] as? String == "user",
                  json["isMeta"] as? Bool != true,
                  let message = json["message"] as? [String: Any],
                  let msgContent = Self.firstDisplayText(in: message) else {
                continue
            }
            latestUserMessage = Self.truncateMessage(msgContent, maxLength: SessionState.maxLatestMessageLength)
            break
        }

        return ConversationInfo(
            summary: summary,
            lastMessage: Self.truncateMessage(lastMessage, maxLength: SessionState.maxLatestMessageLength),
            lastMessageRole: lastMessageRole,
            lastToolName: lastToolName,
            firstUserMessage: firstUserMessage,
            latestUserMessage: latestUserMessage,
            lastUserMessageDate: lastUserMessageDate
        )
    }

    private static func contentBlocks(in message: [String: Any]) -> [[String: Any]] {
        if let text = message["content"] as? String {
            return [["type": "text", "text": text]]
        }

        if let contentArray = message["content"] as? [[String: Any]] {
            return contentArray
        }

        return []
    }

    private static func firstDisplayText(in message: [String: Any]) -> String? {
        for block in contentBlocks(in: message) {
            guard block["type"] as? String == "text",
                  let text = block["text"] as? String,
                  let sanitizedText = SessionTextSanitizer.sanitizedDisplayText(text),
                  isDisplayableText(sanitizedText) else {
                continue
            }
            return sanitizedText
        }

        return nil
    }

    private static func isDisplayableText(_ text: String) -> Bool {
        !text.hasPrefix("<command-name>")
            && !text.hasPrefix("<local-command")
            && !text.hasPrefix("Caveat:")
    }

    /// Format tool input for display in instance list
    private static func formatToolInput(_ input: [String: Any]?, toolName: String) -> String {
        guard let input = input else { return "" }

        switch toolName {
        case "Read", "Write", "Edit":
            if let filePath = input["file_path"] as? String {
                return (filePath as NSString).lastPathComponent
            }
        case "Bash":
            if let command = input["command"] as? String {
                return command
            }
        case "Grep":
            if let pattern = input["pattern"] as? String {
                return pattern
            }
        case "Glob":
            if let pattern = input["pattern"] as? String {
                return pattern
            }
        case "Task":
            if let description = input["description"] as? String {
                return description
            }
        case "WebFetch":
            if let url = input["url"] as? String {
                return url
            }
        case "WebSearch":
            if let query = input["query"] as? String {
                return query
            }
        default:
            for (_, value) in input {
                if let str = value as? String, !str.isEmpty {
                    return str
                }
            }
        }
        return ""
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

    // MARK: - Full Conversation Parsing

    /// Parse full conversation history for tool tracking and conversation info.
    /// Returns ConversationInfo built from the incremental state, avoiding a second full-file read.
    @discardableResult
    func parseFullConversation(sessionId: String, cwd: String, explicitFilePath: String? = nil) -> ConversationInfo {
        let sessionFile = Self.sessionFilePath(sessionId: sessionId, cwd: cwd, explicitFilePath: explicitFilePath)
        let transcriptFormat = Self.transcriptFormat(for: sessionFile)

        guard FileManager.default.fileExists(atPath: sessionFile) else {
            return ConversationInfo.empty
        }

        if transcriptFormat == .codeBuddyHistory {
            let snapshot = parseCodeBuddyHistorySnapshot(filePath: sessionFile)
            var state = incrementalState[sessionId] ?? IncrementalParseState()
            state.completedToolIds = snapshot.completedToolIds
            incrementalState[sessionId] = state
            return snapshot.conversationInfo
        }

        var state = incrementalState[sessionId] ?? IncrementalParseState()
        parseNewLines(filePath: sessionFile, state: &state, transcriptFormat: transcriptFormat)
        incrementalState[sessionId] = state
        return buildConversationInfo(from: state)
    }

    /// Result of incremental parsing
    struct IncrementalParseResult {
        let completedToolIds: Set<String>
        let clearDetected: Bool
        let conversationInfo: ConversationInfo
    }

    /// Parse only NEW lines since last call (efficient incremental updates)
    func parseIncremental(sessionId: String, cwd: String, explicitFilePath: String? = nil) -> IncrementalParseResult {
        let sessionFile = Self.sessionFilePath(sessionId: sessionId, cwd: cwd, explicitFilePath: explicitFilePath)
        let transcriptFormat = Self.transcriptFormat(for: sessionFile)

        let emptyInfo = ConversationInfo(summary: nil, lastMessage: nil, lastMessageRole: nil, lastToolName: nil, firstUserMessage: nil, latestUserMessage: nil, lastUserMessageDate: nil)

        guard FileManager.default.fileExists(atPath: sessionFile) else {
            return IncrementalParseResult(
                completedToolIds: [],
                clearDetected: false,
                conversationInfo: emptyInfo
            )
        }

        if transcriptFormat == .codeBuddyHistory {
            var state = incrementalState[sessionId] ?? IncrementalParseState()
            let snapshot = parseCodeBuddyHistorySnapshot(filePath: sessionFile)
            state.completedToolIds = snapshot.completedToolIds
            incrementalState[sessionId] = state

            return IncrementalParseResult(
                completedToolIds: snapshot.completedToolIds,
                clearDetected: false,
                conversationInfo: snapshot.conversationInfo
            )
        }

        var state = incrementalState[sessionId] ?? IncrementalParseState()
        parseNewLines(filePath: sessionFile, state: &state, transcriptFormat: transcriptFormat)
        let clearDetected = state.clearPending
        if clearDetected {
            state.clearPending = false
        }
        incrementalState[sessionId] = state

        return IncrementalParseResult(
            completedToolIds: state.completedToolIds,
            clearDetected: clearDetected,
            conversationInfo: buildConversationInfo(from: state)
        )
    }

    /// Maximum bytes to read on initial (offset=0) incremental parse.
    /// Avoids reading multi-MB JSONL files entirely into memory.
    private static let maxInitialReadBytes: UInt64 = 2 * 1024 * 1024  // 2MB

    /// Parse only new lines since last read (incremental).
    /// Updates state for tool tracking, conversation info, and /clear detection.
    private func parseNewLines(
        filePath: String,
        state: inout IncrementalParseState,
        transcriptFormat: TranscriptFormat
    ) {
        guard let fileHandle = FileHandle(forReadingAtPath: filePath) else {
            return
        }
        defer { try? fileHandle.close() }

        let fileSize: UInt64
        do {
            fileSize = try fileHandle.seekToEnd()
        } catch {
            return
        }

        if fileSize < state.lastFileOffset {
            state = IncrementalParseState()
        }

        if fileSize == state.lastFileOffset {
            return
        }

        // For initial read (offset=0), limit to last N bytes to avoid huge memory spike
        let readOffset: UInt64
        if state.lastFileOffset == 0 && fileSize > Self.maxInitialReadBytes {
            readOffset = fileSize - Self.maxInitialReadBytes
        } else {
            readOffset = state.lastFileOffset
        }

        do {
            try fileHandle.seek(toOffset: readOffset)
        } catch {
            return
        }

        guard let newData = try? fileHandle.readToEnd(),
              let newContent = String(data: newData, encoding: .utf8) else {
            return
        }

        state.clearPending = false
        let isIncrementalRead = state.lastFileOffset > 0
        let lines = newContent.components(separatedBy: "\n")

        if transcriptFormat == .openClaw {
            for line in lines where !line.isEmpty {
                guard let lineData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    continue
                }
                extractOpenClawConversationInfo(from: json, state: &state)
            }

            state.lastFileOffset = fileSize
            return
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        for line in lines where !line.isEmpty {
            if line.contains("<command-name>/clear</command-name>") {
                state.seenToolIds = []
                state.toolIdToName = [:]
                state.completedToolIds = []
                state.summaryText = nil
                state.lastUserRole = nil
                state.lastUserText = nil
                state.latestUserText = nil
                state.firstUserText = nil
                state.lastUserDate = nil
                state.lastToolName = nil

                if isIncrementalRead {
                    state.clearPending = true
                    state.lastClearOffset = state.lastFileOffset
                    Self.logger.debug("/clear detected (new), will notify UI")
                }
                continue
            }

            if line.contains("\"tool_result\"") {
                if let lineData = line.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let messageDict = json["message"] as? [String: Any],
                   let contentArray = messageDict["content"] as? [[String: Any]] {
                    for block in contentArray {
                        if block["type"] as? String == "tool_result",
                           let toolUseId = block["tool_use_id"] as? String {
                            state.completedToolIds.insert(toolUseId)
                        }
                    }
                }
                // Update lastMessageRole to "tool" for tool results
                if let lineData = line.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let toolName = json["toolName"] as? String {
                    state.lastUserRole = "tool"
                    state.lastToolName = toolName
                    // Use toolName as lastMessage for tool results
                    state.lastUserText = toolName
                }
            } else if line.contains("\"type\":\"summary\"") {
                if let lineData = line.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let summaryText = json["summary"] as? String {
                    state.summaryText = summaryText
                }
            } else if line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\"") {
                if let lineData = line.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    extractClaudeLikeConversationInfo(from: json, state: &state, formatter: formatter)
                }
            }
        }

        state.lastFileOffset = fileSize
    }

    /// Get set of completed tool IDs for a session
    func completedToolIds(for sessionId: String) -> Set<String> {
        return incrementalState[sessionId]?.completedToolIds ?? []
    }

    /// Build ConversationInfo from the incremental state fields.
    /// This avoids a full-file re-read via parse() after incremental parsing.
    private func buildConversationInfo(from state: IncrementalParseState) -> ConversationInfo {
        return ConversationInfo(
            summary: state.summaryText,
            lastMessage: Self.truncateMessage(state.lastUserText, maxLength: SessionState.maxLatestMessageLength),
            lastMessageRole: state.lastUserRole,
            lastToolName: state.lastToolName,
            firstUserMessage: state.firstUserText,
            latestUserMessage: state.latestUserText,
            lastUserMessageDate: state.lastUserDate
        )
    }

    /// Extract conversation info from a Claude-like JSONL line (user/assistant type)
    private func extractClaudeLikeConversationInfo(
        from json: [String: Any],
        state: inout IncrementalParseState,
        formatter: ISO8601DateFormatter
    ) {
        guard let type = json["type"] as? String else { return }
        if json["isMeta"] as? Bool == true { return }
        guard let messageDict = json["message"] as? [String: Any] else { return }

        let role: String = type == "user" ? "user" : "assistant"

        // Extract text content and tool use info from content blocks
        var displayText: String? = nil
        var toolName: String? = nil

        if let content = messageDict["content"] as? String {
            if !content.hasPrefix("<command-name>") && !content.hasPrefix("<local-command") && !content.hasPrefix("Caveat:") {
                if let sanitized = SessionTextSanitizer.sanitizedDisplayText(content) {
                    if !sanitized.hasPrefix("[Request interrupted by user") {
                        displayText = sanitized
                    }
                }
            }
        } else if let contentArray = messageDict["content"] as? [[String: Any]] {
            for block in contentArray.reversed() {
                if let blockType = block["type"] as? String {
                    switch blockType {
                    case "text":
                        if let text = block["text"] as? String,
                           let sanitized = SessionTextSanitizer.sanitizedDisplayText(text) {
                            if !sanitized.hasPrefix("[Request interrupted by user") {
                                displayText = sanitized
                            }
                        }
                    case "tool_use":
                        if let tId = block["id"] as? String {
                            if !state.seenToolIds.contains(tId) {
                                state.seenToolIds.insert(tId)
                                if let tName = block["name"] as? String {
                                    state.toolIdToName[tId] = tName
                                }
                            }
                        }
                        if toolName == nil, let tName = block["name"] as? String {
                            toolName = tName
                        }
                    default:
                        break
                    }
                }
            }
        }

        // Update state
        if role == "user", displayText != nil {
            if state.firstUserText == nil {
                state.firstUserText = Self.truncateMessage(displayText, maxLength: SessionState.maxFirstPromptLength)
            }
            state.latestUserText = Self.truncateMessage(displayText, maxLength: SessionState.maxLatestMessageLength)
            if let timestampStr = json["timestamp"] as? String {
                state.lastUserDate = formatter.date(from: timestampStr)
            }
        }

        if let displayText {
            state.lastUserRole = role
            state.lastUserText = displayText
        }

        if let toolName {
            state.lastToolName = toolName
            state.lastUserRole = "tool"
            state.lastUserText = toolName
        }
    }

    /// Extract conversation info from an OpenClaw JSONL line
    private func extractOpenClawConversationInfo(
        from json: [String: Any],
        state: inout IncrementalParseState
    ) {
        guard json["type"] as? String == "message",
              let messageDict = json["message"] as? [String: Any],
              let roleString = messageDict["role"] as? String else {
            return
        }

        var text: String? = nil
        if let contentArray = messageDict["content"] as? [[String: Any]] {
            for block in contentArray {
                if block["type"] as? String == "text",
                   let t = block["text"] as? String,
                   let sanitized = SessionTextSanitizer.sanitizedDisplayText(t),
                   !sanitized.isEmpty {
                    text = sanitized
                    break
                }
            }
        }

        guard let text, !text.isEmpty else { return }

        state.lastUserRole = roleString
        state.lastUserText = text

        if roleString == "user" {
            if state.firstUserText == nil {
                state.firstUserText = Self.truncateMessage(text, maxLength: SessionState.maxFirstPromptLength)
            }
            state.latestUserText = Self.truncateMessage(text, maxLength: SessionState.maxLatestMessageLength)
            if let timestampStr = json["timestamp"] as? String {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                state.lastUserDate = formatter.date(from: timestampStr)
            }
        }
    }

    /// Reset incremental state for a session (call when reloading)
    func resetState(for sessionId: String) {
        incrementalState.removeValue(forKey: sessionId)
    }

    /// Check if a /clear command was detected during the last parse
    /// Returns true once and consumes the pending flag
    func checkAndConsumeClearDetected(for sessionId: String) -> Bool {
        guard var state = incrementalState[sessionId], state.clearPending else {
            return false
        }
        state.clearPending = false
        incrementalState[sessionId] = state
        return true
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

    /// Parse a single OpenClaw JSONL line into a ChatMessage
    private func parseOpenClawMessageLine(_ json: [String: Any]) -> ChatMessage? {
        guard json["type"] as? String == "message",
              let messageDict = json["message"] as? [String: Any],
              let roleString = messageDict["role"] as? String else {
            return nil
        }

        let chatRole: ChatRole
        switch roleString {
        case "user": chatRole = .user
        case "assistant": chatRole = .assistant
        default: return nil
        }

        var blocks: [MessageBlock] = []
        if let contentArray = messageDict["content"] as? [[String: Any]] {
            for block in contentArray {
                if block["type"] as? String == "text",
                   let text = block["text"] as? String,
                   let sanitized = SessionTextSanitizer.sanitizedDisplayText(text),
                   !sanitized.isEmpty {
                    blocks.append(.text(sanitized))
                }
            }
        }

        guard !blocks.isEmpty else { return nil }

        let timestamp: Date?
        if let timestampStr = json["timestamp"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            timestamp = formatter.date(from: timestampStr)
        } else {
            timestamp = nil
        }

        return ChatMessage(
            id: UUID().uuidString,
            role: chatRole,
            timestamp: timestamp ?? Date(),
            content: blocks
        )
    }

    private func parseOpenClawContent(_ content: String) -> ConversationInfo {
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }

        var firstUserMessage: String?
        var latestUserMessage: String?
        var lastMessage: String?
        var lastMessageRole: String?
        var lastUserMessageDate: Date?

        for line in lines {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let message = parseOpenClawMessageLine(json) else {
                continue
            }

            if firstUserMessage == nil, message.role == .user {
                firstUserMessage = Self.truncateMessage(message.textContent, maxLength: SessionState.maxFirstPromptLength)
            }

            let text = message.textContent
            guard !text.isEmpty else { continue }
            lastMessage = text
            lastMessageRole = message.role.rawValue
            if message.role == .user {
                latestUserMessage = Self.truncateMessage(text, maxLength: SessionState.maxLatestMessageLength)
                lastUserMessageDate = message.timestamp
            }
        }

        return ConversationInfo(
            summary: nil,
            lastMessage: Self.truncateMessage(lastMessage, maxLength: SessionState.maxLatestMessageLength),
            lastMessageRole: lastMessageRole,
            lastToolName: nil,
            firstUserMessage: firstUserMessage,
            latestUserMessage: latestUserMessage,
            lastUserMessageDate: lastUserMessageDate
        )
    }

    private struct CodeBuddyHistorySnapshot {
        let completedToolIds: Set<String>
        let conversationInfo: ConversationInfo
    }

    private func parseCodeBuddyHistory(filePath: String) -> ConversationInfo {
        let snapshot = parseCodeBuddyHistorySnapshot(filePath: filePath)
        return snapshot.conversationInfo
    }

    private func parseCodeBuddyHistorySnapshot(filePath: String) -> CodeBuddyHistorySnapshot {
        guard
            let data = FileManager.default.contents(atPath: filePath),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return CodeBuddyHistorySnapshot(
                completedToolIds: [],
                conversationInfo: ConversationInfo(summary: nil, lastMessage: nil, lastMessageRole: nil, lastToolName: nil, firstUserMessage: nil, latestUserMessage: nil, lastUserMessageDate: nil)
            )
        }

        let messageEntries = json["messages"] as? [[String: Any]] ?? []
        let requests = json["requests"] as? [[String: Any]] ?? []
        let messagesDirectoryURL = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("messages", isDirectory: true)

        var timestampByMessageID: [String: Date] = [:]
        for request in requests {
            let messageIDs = request["messages"] as? [String] ?? []
            let baseTimestamp = codeBuddyHistoryTimestamp(from: request["startedAt"])
            for (index, messageID) in messageIDs.enumerated() {
                if let baseTimestamp {
                    timestampByMessageID[messageID] = baseTimestamp.addingTimeInterval(TimeInterval(index) * 0.001)
                }
            }
        }

        var seenToolIDs: Set<String> = []
        var toolIDToName: [String: String] = [:]
        var completedToolIDs: Set<String> = []

        // Conversation info tracking
        var firstUserMessage: String?
        var latestUserMessage: String?
        var lastMessage: String?
        var lastMessageRole: String?
        var lastToolName: String?
        var lastUserMessageDate: Date?

        for entry in messageEntries {
            guard
                let messageID = entry["id"] as? String,
                let role = entry["role"] as? String
            else {
                continue
            }

            let messageURL = messagesDirectoryURL.appendingPathComponent("\(messageID).json", isDirectory: false)
            guard
                let messageData = FileManager.default.contents(atPath: messageURL.path),
                let messageJSON = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any]
            else {
                continue
            }

            let timestamp = timestampByMessageID[messageID]
                ?? codeBuddyHistoryTimestamp(from: messageJSON["createdAt"])
                ?? codeBuddyHistoryTimestamp(from: messageJSON["updatedAt"])
                ?? ((try? messageURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
                ?? Date()

            if role == "tool" {
                parseCodeBuddyHistoryToolMessage(
                    messageJSON,
                    completedToolIDs: &completedToolIDs,
                    toolIDToName: &toolIDToName
                )
                continue
            }

            // Extract conversation info from user/assistant messages
            guard let messageDict = Self.codeBuddyHistoryMessagePayload(from: messageJSON["message"]) else {
                continue
            }

            var textBlocks: [String] = []
            var toolUseName: String? = nil

            if let content = messageDict["content"] as? String {
                if let sanitized = sanitizedCodeBuddyHistoryText(content), !sanitized.isEmpty {
                    textBlocks.append(sanitized)
                }
            } else if let contentArray = messageDict["content"] as? [[String: Any]] {
                for block in contentArray {
                    guard let blockType = block["type"] as? String else { continue }
                    switch blockType {
                    case "text":
                        if let text = block["text"] as? String,
                           let sanitized = sanitizedCodeBuddyHistoryText(text),
                           !sanitized.isEmpty {
                            textBlocks.append(sanitized)
                        }
                    case "tool-call":
                        if let toolID = (block["toolCallId"] as? String) ?? (block["id"] as? String),
                           let toolName = (block["toolName"] as? String) ?? (block["name"] as? String),
                           seenToolIDs.insert(toolID).inserted {
                            toolIDToName[toolID] = toolName
                            toolUseName = toolName
                        }
                    case "tool_use":
                        if let toolID = block["id"] as? String, seenToolIDs.contains(toolID) {
                            continue
                        }
                        if let toolID = block["id"] as? String {
                            seenToolIDs.insert(toolID)
                        }
                        if let toolName = block["name"] as? String,
                           let toolID = block["id"] as? String {
                            toolIDToName[toolID] = toolName
                            toolUseName = toolName
                        }
                    default:
                        continue
                    }
                }
            }

            // Update conversation info
            if role == "user" {
                if let text = textBlocks.first, firstUserMessage == nil {
                    firstUserMessage = Self.truncateMessage(text, maxLength: SessionState.maxFirstPromptLength)
                }
                if let text = textBlocks.last, !text.isEmpty {
                    latestUserMessage = Self.truncateMessage(text, maxLength: SessionState.maxLatestMessageLength)
                }
                if !textBlocks.isEmpty {
                    lastUserMessageDate = timestamp
                }
            }

            if let toolUseName {
                lastMessage = toolUseName
                lastMessageRole = "tool"
                lastToolName = toolUseName
            } else if let text = textBlocks.last, !text.isEmpty {
                lastMessage = Self.truncateMessage(text, maxLength: SessionState.maxLatestMessageLength)
                lastMessageRole = role
            }
        }

        let conversationInfo = ConversationInfo(
            summary: nil,
            lastMessage: lastMessage,
            lastMessageRole: lastMessageRole,
            lastToolName: lastToolName,
            firstUserMessage: firstUserMessage,
            latestUserMessage: latestUserMessage,
            lastUserMessageDate: lastUserMessageDate
        )

        return CodeBuddyHistorySnapshot(
            completedToolIds: completedToolIDs,
            conversationInfo: conversationInfo
        )
    }

    private func parseCodeBuddyHistoryToolMessage(
        _ messageJSON: [String: Any],
        completedToolIDs: inout Set<String>,
        toolIDToName: inout [String: String]
    ) {
        guard let messageDict = Self.codeBuddyHistoryMessagePayload(from: messageJSON["message"]),
              let contentArray = messageDict["content"] as? [[String: Any]] else {
            return
        }

        for block in contentArray {
            guard
                block["type"] as? String == "tool-result",
                let toolID = (block["toolCallId"] as? String) ?? (block["tool_use_id"] as? String)
            else {
                continue
            }

            let toolName = (block["toolName"] as? String) ?? toolIDToName[toolID]
            if let toolName {
                toolIDToName[toolID] = toolName
            }

            completedToolIDs.insert(toolID)
        }
    }

    private func sanitizedCodeBuddyHistoryText(_ text: String?) -> String? {
        guard let text else { return nil }

        if let extractedUserQuery = Self.extractTaggedText(
            from: text,
            startTag: "<user_query>",
            endTag: "</user_query>"
        ) {
            if let formattedQuestionAnswer = Self.formatQuestionAnswerPayload(extractedUserQuery) {
                return SessionTextSanitizer.sanitizedDisplayText(formattedQuestionAnswer)
            }
            return SessionTextSanitizer.sanitizedDisplayText(extractedUserQuery)
        }

        if let formattedQuestionAnswer = Self.formatQuestionAnswerPayload(text) {
            return SessionTextSanitizer.sanitizedDisplayText(formattedQuestionAnswer)
        }
        return SessionTextSanitizer.sanitizedDisplayText(text)
    }

    private static func extractTaggedText(
        from text: String,
        startTag: String,
        endTag: String
    ) -> String? {
        guard
            let startRange = text.range(of: startTag),
            let endRange = text.range(of: endTag, range: startRange.upperBound..<text.endIndex)
        else {
            return nil
        }

        let extracted = text[startRange.upperBound..<endRange.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return extracted.isEmpty ? nil : String(extracted)
    }

    private static func formatQuestionAnswerPayload(_ text: String) -> String? {
        guard let payload = extractTaggedText(
            from: text,
            startTag: "<question_answer>",
            endTag: "</question_answer>"
        ) else {
            return nil
        }

        let questionItemPattern = #"<question_item\b[^>]*>([\s\S]*?)</question_item>"#
        guard let itemRegex = try? NSRegularExpression(pattern: questionItemPattern) else {
            return nil
        }

        let payloadRange = NSRange(payload.startIndex..<payload.endIndex, in: payload)
        let itemMatches = itemRegex.matches(in: payload, range: payloadRange)
        guard !itemMatches.isEmpty else { return nil }

        let formattedSections = itemMatches.compactMap { match -> String? in
            guard
                let itemRange = Range(match.range(at: 1), in: payload),
                let question = extractTaggedText(
                    from: String(payload[itemRange]),
                    startTag: "<question>",
                    endTag: "</question>"
                )
            else {
                return nil
            }

            let answersText = extractTaggedText(
                from: String(payload[itemRange]),
                startTag: "<answers>",
                endTag: "</answers>"
            ) ?? ""

            let normalizedAnswers = answersText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")

            if normalizedAnswers.isEmpty {
                return "问题：\(question)"
            }

            return "问题：\(question)\n回答：\(normalizedAnswers)"
        }

        guard !formattedSections.isEmpty else { return nil }
        return formattedSections.joined(separator: "\n\n")
    }

    private static func codeBuddyHistoryMessagePayload(from rawValue: Any?) -> [String: Any]? {
        if let dict = rawValue as? [String: Any] {
            return dict
        }

        guard
            let string = rawValue as? String,
            let data = string.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        return dict
    }

    private static func stringDictionary(from rawValue: Any?) -> [String: String] {
        guard let dictionary = rawValue as? [String: Any] else { return [:] }

        return dictionary.reduce(into: [String: String]()) { partial, entry in
            if let stringValue = entry.value as? String {
                partial[entry.key] = stringValue
            } else if let intValue = entry.value as? Int {
                partial[entry.key] = String(intValue)
            } else if let doubleValue = entry.value as? Double {
                partial[entry.key] = String(doubleValue)
            } else if let boolValue = entry.value as? Bool {
                partial[entry.key] = boolValue ? "true" : "false"
            } else if JSONSerialization.isValidJSONObject(entry.value),
                      let data = try? JSONSerialization.data(withJSONObject: entry.value, options: [.sortedKeys]),
                      let json = String(data: data, encoding: .utf8) {
                partial[entry.key] = json
            }
        }
    }

    private func codeBuddyHistoryTimestamp(from rawValue: Any?) -> Date? {
        if let timestamp = rawValue as? TimeInterval {
            return timestamp > 1_000_000_000_000
                ? Date(timeIntervalSince1970: timestamp / 1000)
                : Date(timeIntervalSince1970: timestamp)
        }

        if let timestamp = rawValue as? Int {
            return timestamp > 1_000_000_000_000
                ? Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000)
                : Date(timeIntervalSince1970: TimeInterval(timestamp))
        }

        if let string = rawValue as? String {
            if let timestamp = TimeInterval(string) {
                return timestamp > 1_000_000_000_000
                    ? Date(timeIntervalSince1970: timestamp / 1000)
                    : Date(timeIntervalSince1970: timestamp)
            }

            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: string)
        }

        return nil
    }

    private static func serializedJSONString(from object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    func qoderFallbackIntervention(sessionId: String) -> SessionIntervention? {
        guard let historyPath = Self.qoderConversationHistoryPath(sessionId: sessionId),
              let content = try? String(contentsOfFile: historyPath, encoding: .utf8) else {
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
              let content = try? String(contentsOfFile: sessionFile, encoding: .utf8) else {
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
              let content = try? String(contentsOfFile: sessionFile, encoding: .utf8) else {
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

    /// Parse subagent tools from an agent JSONL file
    func parseSubagentTools(agentId: String, cwd: String) -> [SubagentToolInfo] {
        guard !agentId.isEmpty else { return [] }

        let projectDir = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
        let agentFile = NSHomeDirectory() + "/.claude/projects/" + projectDir + "/agent-" + agentId + ".jsonl"

        guard FileManager.default.fileExists(atPath: agentFile),
              let content = try? String(contentsOfFile: agentFile, encoding: .utf8) else {
            return []
        }

        var tools: [SubagentToolInfo] = []
        var seenToolIds: Set<String> = []
        var completedToolIds: Set<String> = []

        for line in content.components(separatedBy: "\n") where !line.isEmpty {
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

        for line in content.components(separatedBy: "\n") where !line.isEmpty {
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
                } else if JSONSerialization.isValidJSONObject(value),
                          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
                          let json = String(data: data, encoding: .utf8) {
                    input[key] = json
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

/// Info about a subagent tool call parsed from JSONL
struct SubagentToolInfo: Sendable {
    let id: String
    let name: String
    let input: [String: String]
    let isCompleted: Bool
    let timestamp: String?
}

// MARK: - Static Subagent Tools Parsing

extension ConversationParser {
    /// Parse subagent tools from an agent JSONL file (static, synchronous version)
    nonisolated static func parseSubagentToolsSync(agentId: String, cwd: String) -> [SubagentToolInfo] {
        guard !agentId.isEmpty else { return [] }

        let projectDir = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
        let agentFile = NSHomeDirectory() + "/.claude/projects/" + projectDir + "/agent-" + agentId + ".jsonl"

        guard FileManager.default.fileExists(atPath: agentFile),
              let content = try? String(contentsOfFile: agentFile, encoding: .utf8) else {
            return []
        }

        var tools: [SubagentToolInfo] = []
        var seenToolIds: Set<String> = []
        var completedToolIds: Set<String> = []

        for line in content.components(separatedBy: "\n") where !line.isEmpty {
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

        for line in content.components(separatedBy: "\n") where !line.isEmpty {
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
