//
//  AgentFileWatcher.swift
//  PingIsland
//
//  Watches agent JSONL files for real-time subagent tool updates.
//  Each Task tool gets its own watcher for its agent file.
//

import Foundation
import os.log

/// Logger for agent file watcher
private let logger = AppLogger.logger(category: "AgentFileWatcher")

/// Protocol for receiving agent file update notifications
@MainActor
protocol AgentFileWatcherDelegate: AnyObject {
    func didUpdateAgentTools(sessionId: String, taskToolId: String, tools: [SubagentToolInfo])
}

/// Watches a single agent JSONL file for tool updates
class AgentFileWatcher {
    private var fileHandle: FileHandle?
    private var source: DispatchSourceFileSystemObject?
    private var lastOffset: UInt64 = 0
    private let sessionId: String
    private let taskToolId: String
    private let agentId: String
    private let cwd: String
    private let filePath: String
    private let queue = DispatchQueue(label: "com.wudanwu.pingisland.agentfilewatcher", qos: .userInitiated)

    /// Track seen tool IDs to avoid duplicates
    private var seenToolIds: Set<String> = []
    /// Track completed tool IDs from tool_result entries
    private var completedToolIds: Set<String> = []
    /// Cached full tool list for incremental merging
    private var existingTools: [SubagentToolInfo] = []

    weak var delegate: AgentFileWatcherDelegate?

    init(sessionId: String, taskToolId: String, agentId: String, cwd: String) {
        self.sessionId = sessionId
        self.taskToolId = taskToolId
        self.agentId = agentId
        self.cwd = cwd

        let projectDir = cwd.replacingOccurrences(of: "/", with: "-")
                            .replacingOccurrences(of: ".", with: "-")
        self.filePath = NSHomeDirectory() + "/.claude/projects/" + projectDir + "/agent-" + agentId + ".jsonl"
    }

    /// Start watching the agent file
    func start() {
        queue.async { [weak self] in
            self?.startWatching()
        }
    }

    private func startWatching() {
        stopInternal()

        guard FileManager.default.fileExists(atPath: filePath),
              let handle = FileHandle(forReadingAtPath: filePath) else {
            logger.warning("Failed to open agent file: \(self.filePath, privacy: .public)")
            return
        }

        fileHandle = handle
        lastOffset = 0
        parseTools()

        do {
            lastOffset = try handle.seekToEnd()
        } catch {
            logger.error("Failed to seek to end: \(error.localizedDescription, privacy: .public)")
            return
        }

        let fd = handle.fileDescriptor
        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend],
            queue: queue
        )

        newSource.setEventHandler { [weak self] in
            self?.parseTools()
        }

        newSource.setCancelHandler { [weak self] in
            try? self?.fileHandle?.close()
            self?.fileHandle = nil
        }

        source = newSource
        newSource.resume()

        logger.debug("Started watching agent file: \(self.agentId.prefix(8), privacy: .public) for task: \(self.taskToolId.prefix(12), privacy: .public)")
    }

    private func parseTools() {
        guard let handle = fileHandle else { return }

        let currentSize: UInt64
        do {
            currentSize = try handle.seekToEnd()
        } catch {
            return
        }

        // If file hasn't grown, nothing new to parse
        guard currentSize > lastOffset else { return }

        // Read only the new bytes since last read
        do {
            try handle.seek(toOffset: lastOffset)
        } catch {
            return
        }

        guard let newData = try? handle.readDataToEndOfFile() else {
            lastOffset = currentSize
            return
        }
        lastOffset = currentSize

        guard let newContent = String(data: newData, encoding: .utf8) else { return }

        // Parse only new lines for tool_use entries
        var newTools: [SubagentToolInfo] = []
        var newCompletedIds: Set<String> = []

        for line in newContent.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let messageDict = json["message"] as? [String: Any],
                  let contentArray = messageDict["content"] as? [[String: Any]] else {
                continue
            }

            for block in contentArray {
                // Track completed tool IDs
                if block["type"] as? String == "tool_result",
                   let toolUseId = block["tool_use_id"] as? String {
                    newCompletedIds.insert(toolUseId)
                }

                // Track new tool_use entries
                if block["type"] as? String == "tool_use",
                   let toolId = block["id"] as? String,
                   let toolName = block["name"] as? String,
                   !seenToolIds.contains(toolId) {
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

                    let timestamp = json["timestamp"] as? String
                    newTools.append(SubagentToolInfo(
                        id: toolId,
                        name: toolName,
                        input: input,
                        isCompleted: newCompletedIds.contains(toolId),
                        timestamp: timestamp
                    ))
                }
            }
        }

        // Mark previously seen tools as completed if we got their results
        for toolId in newCompletedIds {
            completedToolIds.insert(toolId)
        }

        guard !newTools.isEmpty || !newCompletedIds.isEmpty else { return }

        // Build full tool list: existing + new
        let updatedExisting = existingTools.map { tool -> SubagentToolInfo in
            if newCompletedIds.contains(tool.id) && !tool.isCompleted {
                return SubagentToolInfo(
                    id: tool.id, name: tool.name, input: tool.input,
                    isCompleted: true, timestamp: tool.timestamp
                )
            }
            return tool
        }
        let allTools = updatedExisting + newTools

        // Update existing tools cache
        existingTools = allTools

        logger.debug("Agent \(self.agentId.prefix(8), privacy: .public): +\(newTools.count) new tools, \(allTools.count) total")

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.didUpdateAgentTools(
                sessionId: self.sessionId,
                taskToolId: self.taskToolId,
                tools: allTools
            )
        }
    }

    /// Stop watching
    func stop() {
        queue.async { [weak self] in
            self?.stopInternal()
        }
    }

    private func stopInternal() {
        if source != nil {
            logger.debug("Stopped watching agent file: \(self.agentId.prefix(8), privacy: .public)")
        }
        source?.cancel()
        source = nil
    }

    deinit {
        source?.cancel()
    }
}

// MARK: - Agent File Watcher Manager

/// Manages agent file watchers for active Task tools
@MainActor
class AgentFileWatcherManager {
    static let shared = AgentFileWatcherManager()

    /// Active watchers keyed by "sessionId-taskToolId"
    private var watchers: [String: AgentFileWatcher] = [:]

    weak var delegate: AgentFileWatcherDelegate?

    private init() {}

    func startWatching(sessionId: String, taskToolId: String, agentId: String, cwd: String) {
        let key = "\(sessionId)-\(taskToolId)"
        guard watchers[key] == nil else { return }

        let watcher = AgentFileWatcher(
            sessionId: sessionId,
            taskToolId: taskToolId,
            agentId: agentId,
            cwd: cwd
        )
        watcher.delegate = delegate
        watcher.start()
        watchers[key] = watcher

        logger.info("Started agent watcher for task \(taskToolId.prefix(12), privacy: .public)")
    }

    /// Stop watching a specific Task's agent file
    func stopWatching(sessionId: String, taskToolId: String) {
        let key = "\(sessionId)-\(taskToolId)"
        watchers[key]?.stop()
        watchers.removeValue(forKey: key)
    }

    /// Stop all watchers for a session
    func stopWatchingSession(sessionId: String) {
        let keysToRemove = watchers.keys.filter { $0.hasPrefix(sessionId) }
        for key in keysToRemove {
            watchers[key]?.stop()
            watchers.removeValue(forKey: key)
        }
    }

    /// Stop all watchers
    func stopAll() {
        for (_, watcher) in watchers {
            watcher.stop()
        }
        watchers.removeAll()
    }

    /// Check if we're watching a Task's agent file
    func isWatching(sessionId: String, taskToolId: String) -> Bool {
        let key = "\(sessionId)-\(taskToolId)"
        return watchers[key] != nil
    }
}

// MARK: - Agent File Watcher Bridge

/// Bridge between AgentFileWatcherManager and SessionStore
/// Converts delegate callbacks into SessionEvent processing
@MainActor
class AgentFileWatcherBridge: AgentFileWatcherDelegate {
    static let shared = AgentFileWatcherBridge()

    private init() {}

    func didUpdateAgentTools(sessionId: String, taskToolId: String, tools: [SubagentToolInfo]) {
        Task {
            await SessionStore.shared.process(
                .agentFileUpdated(sessionId: sessionId, taskToolId: taskToolId, tools: tools)
            )
        }
    }
}
