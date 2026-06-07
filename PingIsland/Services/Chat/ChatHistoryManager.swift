//
//  ChatHistoryManager.swift
//  PingIsland
//
//  Model definitions for chat history items.
//  ChatView was removed; this file only contains shared model types.
//

import Foundation

// MARK: - Models

struct ChatHistoryItem: Identifiable, Equatable, Sendable {
    let id: String
    let type: ChatHistoryItemType
    let timestamp: Date

    static func == (lhs: ChatHistoryItem, rhs: ChatHistoryItem) -> Bool {
        lhs.id == rhs.id && lhs.type == rhs.type
    }
}

enum ChatHistoryItemType: Equatable, Sendable {
    case user(String)
    case assistant(String)
    case toolCall(ToolCallItem)
    case thinking(String)
    case interrupted
}

struct ToolCallItem: Equatable, Sendable {
    let name: String
    let inputPreview: String
    var status: ToolStatus
    var timestamp: Date

    nonisolated init(name: String, inputPreview: String, status: ToolStatus, timestamp: Date = Date()) {
        self.name = name
        self.inputPreview = inputPreview
        self.status = status
        self.timestamp = timestamp
    }

    /// Compute input preview from a tool input dictionary.
    /// Called at construction time so the dict doesn't need to be stored.
    /// Optimized to minimize temporary allocations.
    static func computeInputPreview(name: String, input: [String: String]) -> String {
        if let filePath = input["file_path"] ?? input["path"] {
            // Avoid URL allocation — extract last component manually
            if let lastSlash = filePath.lastIndex(of: "/") {
                return String(filePath[filePath.index(after: lastSlash)...])
            }
            return filePath
        }
        if let command = input["command"] {
            // Avoid components(separatedBy:) — find first newline directly
            if let newlineIndex = command.firstIndex(of: "\n") {
                let prefix = command[command.startIndex..<newlineIndex]
                return prefix.count > 60 ? String(prefix.prefix(60)) : String(prefix)
            }
            return command.count > 60 ? String(command.prefix(60)) : command
        }
        if let pattern = input["pattern"] {
            return pattern
        }
        if let query = input["query"] {
            return query
        }
        if let url = input["url"] {
            return url
        }
        if let agentId = input["agentId"] {
            let blocking = input["block"] == "true"
            if blocking { return "Waiting..." }
            // Avoid string interpolation with prefix
            let prefix = agentId.count > 8 ? String(agentId.prefix(8)) : agentId
            return "Checking \(prefix)..."
        }
        if let first = input.values.first {
            return first.count > 60 ? String(first.prefix(60)) : first
        }
        return ""
    }
}

enum ToolStatus: Sendable, CustomStringConvertible {
    case running
    case waitingForApproval
    case success
    case error
    case interrupted

    nonisolated var description: String {
        switch self {
        case .running: return "running"
        case .waitingForApproval: return "waitingForApproval"
        case .success: return "success"
        case .error: return "error"
        case .interrupted: return "interrupted"
        }
    }
}

// Explicit nonisolated Equatable conformance to avoid actor isolation issues
extension ToolStatus: Equatable {
    nonisolated static func == (lhs: ToolStatus, rhs: ToolStatus) -> Bool {
        switch (lhs, rhs) {
        case (.running, .running): return true
        case (.waitingForApproval, .waitingForApproval): return true
        case (.success, .success): return true
        case (.error, .error): return true
        case (.interrupted, .interrupted): return true
        default: return false
        }
    }
}

// MARK: - Subagent Tool Call

/// Represents a tool call made by a subagent (Task tool)
struct SubagentToolCall: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let input: [String: String]
    var status: ToolStatus
    let timestamp: Date

    /// Short description for display
    var displayText: String {
        switch name {
        case "Read":
            if let path = input["file_path"] {
                return URL(fileURLWithPath: path).lastPathComponent
            }
            return "Reading..."
        case "Grep":
            if let pattern = input["pattern"] {
                return "grep: \(pattern)"
            }
            return "Searching..."
        case "Glob":
            if let pattern = input["pattern"] {
                return "glob: \(pattern)"
            }
            return "Finding files..."
        case "Bash":
            if let desc = input["description"] {
                return desc
            }
            if let cmd = input["command"] {
                let firstLine = cmd.components(separatedBy: "\n").first ?? cmd
                return String(firstLine.prefix(40))
            }
            return "Running command..."
        case "Edit":
            if let path = input["file_path"] {
                return "Edit: \(URL(fileURLWithPath: path).lastPathComponent)"
            }
            return "Editing..."
        case "Write":
            if let path = input["file_path"] {
                return "Write: \(URL(fileURLWithPath: path).lastPathComponent)"
            }
            return "Writing..."
        case "WebFetch":
            if let url = input["url"] {
                return "Fetching: \(url.prefix(30))..."
            }
            return "Fetching..."
        case "WebSearch":
            if let query = input["query"] {
                return "Search: \(query.prefix(30))"
            }
            return "Searching web..."
        default:
            return name
        }
    }
}
