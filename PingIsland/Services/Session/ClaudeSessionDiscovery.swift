import Foundation

/// Scans `~/.claude/sessions/<pid>.json` files at startup to discover
/// already-running Claude Code sessions that haven't sent a hook event yet.
enum ClaudeSessionDiscovery {
    private static let sessionsDirectory: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions", isDirectory: true)
    }()

    /// Discover active Claude Code sessions from disk.
    /// Returns session info tuples for sessions whose PID is still alive.
    nonisolated static func discoverActiveSessions() -> [(pid: Int32, sessionId: String, cwd: String)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDirectory.path) else { return [] }

        var results: [(pid: Int32, sessionId: String, cwd: String)] = []

        guard let contents = try? fm.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        for fileURL in contents {
            guard fileURL.pathExtension == "json" else { continue }
            guard let data = try? Data(contentsOf: fileURL) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            guard let pid = json["pid"] as? Int32,
                  let sessionId = json["sessionId"] as? String,
                  let cwd = json["cwd"] as? String else { continue }

            // Verify the process is still alive
            guard pid > 0, Darwin.kill(pid, 0) == 0 else { continue }

            results.append((pid: pid, sessionId: sessionId, cwd: cwd))
        }

        return results
    }
}
