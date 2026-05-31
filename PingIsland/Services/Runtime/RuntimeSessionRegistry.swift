//
//  RuntimeSessionRegistry.swift
//  PingIsland
//
//  Persistent registry for native runtime sessions.
//

import Foundation

struct RuntimeSessionRecord: Codable, Equatable, Sendable {
    let sessionID: String
    let provider: SessionProvider
    let cwd: String
    let createdAt: Date
    var updatedAt: Date
    let resumeToken: String?
    let runtimeIdentifier: String

    nonisolated init(handle: SessionRuntimeHandle, updatedAt: Date = Date()) {
        self.sessionID = handle.sessionID
        self.provider = handle.provider
        self.cwd = handle.cwd
        self.createdAt = handle.createdAt
        self.updatedAt = updatedAt
        self.resumeToken = handle.resumeToken
        self.runtimeIdentifier = handle.runtimeIdentifier
    }
}

/// In-memory registry for native runtime sessions (no disk persistence)
actor RuntimeSessionRegistry {
    static let shared = RuntimeSessionRegistry()

    private var records: [String: RuntimeSessionRecord] = [:]

    func allRecords() -> [String: RuntimeSessionRecord] {
        records
    }

    func record(for sessionID: String) -> RuntimeSessionRecord? {
        records[sessionID]
    }

    func upsert(handle: SessionRuntimeHandle, updatedAt: Date = Date()) {
        records[handle.sessionID] = RuntimeSessionRecord(handle: handle, updatedAt: updatedAt)
    }

    func remove(sessionID: String) {
        records.removeValue(forKey: sessionID)
    }
}
