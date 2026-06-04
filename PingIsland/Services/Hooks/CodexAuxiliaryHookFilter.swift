import Foundation

/// Filters out Codex auxiliary/subagent hooks that should not be shown to users.
struct CodexAuxiliaryHookFilter {
    // MARK: - Known auxiliary prompt prefixes (normalized to lowercase, first ~100 chars)

    /// Codex title generation prompt
    private static let titleGenerationPrefix = "you are a helpful assistant. you will be presented with a user prompt"
    /// Codex ambient suggestions generation
    private static let suggestionsPrefix = "# overview generate 0 to 3 hyperpersonalized suggestions"
    /// Codex suggestions safety/compliance check
    private static let safetyCheckPrefix = "you are an expert at upholding safety and compliance standards for codex ambient suggestions"
    /// Codex memory writing subagent
    private static let memoryWritePrefix = "## memory writing agent"

    /// All known auxiliary prompt prefixes (lowercased, first 80 chars enough to match)
    private static let auxiliaryPrefixes: [String] = [
        titleGenerationPrefix,
        suggestionsPrefix,
        safetyCheckPrefix,
        memoryWritePrefix,
    ]

    private let sessionRetention: TimeInterval
    private var ignoredSessionIDs: [String: Date] = [:]

    init(sessionRetention: TimeInterval = 10 * 60) {
        self.sessionRetention = sessionRetention
    }

    mutating func shouldIgnore(
        provider: SessionProvider,
        sessionId: String,
        eventType: String,
        title: String?,
        preview: String?,
        metadata: [String: String],
        now: Date = Date()
    ) -> Bool {
        pruneExpiredSessions(referenceDate: now)

        guard provider == .codex else { return false }

        if ignoredSessionIDs[sessionId] != nil {
            if eventType == "Stop" || eventType == "SessionEnd" {
                ignoredSessionIDs.removeValue(forKey: sessionId)
            } else {
                ignoredSessionIDs[sessionId] = now
            }
            return true
        }

        guard Self.isCodexAuxiliaryPrompt(metadata, preview: preview, title: title) else {
            return false
        }

        ignoredSessionIDs[sessionId] = now
        return true
    }

    /// Check if the prompt matches any known Codex auxiliary/subagent pattern
    static func isCodexAuxiliaryPrompt(
        _ metadata: [String: String],
        preview: String?,
        title: String?
    ) -> Bool {
        let raw = [metadata["prompt"], metadata["message"], preview, title]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let prompt = normalizedPrompt(raw), !prompt.isEmpty else { return false }

        return auxiliaryPrefixes.contains { prefix in
            prompt.hasPrefix(prefix)
        }
    }

    private mutating func pruneExpiredSessions(referenceDate: Date) {
        ignoredSessionIDs = ignoredSessionIDs.filter { _, seenAt in
            referenceDate.timeIntervalSince(seenAt) < sessionRetention
        }
    }

    private static func normalizedPrompt(_ prompt: String?) -> String? {
        guard let prompt else { return nil }
        let collapsed = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return collapsed.isEmpty ? nil : collapsed
    }

    private func firstNonEmpty(_ values: String?...) -> String? {
        values.compactMap { value -> String? in
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }.first
    }
}
