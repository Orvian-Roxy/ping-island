import Foundation
import os.log

enum RemoteConnectorError: LocalizedError {
    case localBridgeBinaryMissing
    case missingClaudeHookProfile
    case invalidRemoteMessage
    case unsupportedRemotePlatform(String)
    case remoteBridgeDownloadFailed(String)
    case sshFailure(String)
    case bufferOverflow

    var errorDescription: String? {
        switch self {
        case .localBridgeBinaryMissing:
            return "本地 PingIslandBridge 二进制不存在，无法安装到远程主机"
        case .missingClaudeHookProfile:
            return "未找到 hooks 配置模板"
        case .invalidRemoteMessage:
            return "远程桥接返回了无法识别的消息"
        case .unsupportedRemotePlatform(let detail):
            return detail
        case .remoteBridgeDownloadFailed(let detail):
            return detail
        case .sshFailure(let detail):
            return detail
        case .bufferOverflow:
            return "远程桥接输出缓冲区溢出"
        }
    }
}

final class RemoteAttachConnector {
    nonisolated private static let logger = AppLogger.logger(category: "Remote")

    private let endpoint: RemoteEndpoint
    private let password: String?
    private let onMessage: @Sendable (RemoteInboundMessage) async -> Void
    private let onDisconnect: @Sendable (Error?) -> Void

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stdoutBuffer = Data()
    private static let maxStdoutBufferSize = 1_048_576 // 1 MB
    private let disconnectLock = NSLock()
    private var didFinishDisconnect = false
    private var suppressDisconnectCallback = false

    init(
        endpoint: RemoteEndpoint,
        password: String?,
        onMessage: @escaping @Sendable (RemoteInboundMessage) async -> Void,
        onDisconnect: @escaping @Sendable (Error?) -> Void
    ) {
        self.endpoint = endpoint
        self.password = password
        self.onMessage = onMessage
        self.onDisconnect = onDisconnect
    }

    func start() async throws {
        let stdoutPipe = Pipe()
        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        let process = try RemoteSSHCommandRunner.makeSSHProcess(
            target: endpoint.sshTarget,
            port: endpoint.sshPort,
            password: password,
            remoteCommand: "\(shellQuote("\(endpoint.remoteInstallRoot)/bin/ping-island-bridge")) --mode remote-agent-attach --control-socket \(shellQuote(endpoint.remoteControlSocketPath))",
            acceptNewHostKey: true
        )
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe

        try process.run()
        Self.logger.notice(
            "Remote attach process launched endpoint=\(self.endpoint.id.uuidString, privacy: .public) target=\(self.endpoint.sshTarget, privacy: .public) pid=\(process.processIdentifier, privacy: .public)"
        )
        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.drainStdout(from: handle)
        }
        process.terminationHandler = { [weak self] process in
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let stderr = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let error: Error? = if process.terminationStatus == 0 {
                nil
            } else {
                RemoteConnectorError.sshFailure(
                    stderr.isEmpty ? "SSH attach 已断开" : "SSH attach 已断开: \(Self.excerpt(stderr))"
                )
            }

            if process.terminationStatus == 0 {
                Self.logger.notice(
                    "Remote attach process exited cleanly endpoint=\(self?.endpoint.id.uuidString ?? "unknown", privacy: .public) status=\(process.terminationStatus, privacy: .public)"
                )
            } else {
                Self.logger.error(
                    "Remote attach process exited endpoint=\(self?.endpoint.id.uuidString ?? "unknown", privacy: .public) status=\(process.terminationStatus, privacy: .public) stderr=\(Self.excerpt(stderr), privacy: .public)"
                )
            }

            if let self {
                Task { @MainActor in
                    self.finishDisconnect(error)
                }
            }
        }
    }

    func stop() {
        suppressDisconnectCallback = true
        stdoutHandle?.readabilityHandler = nil
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
        stdoutBuffer.removeAll(keepingCapacity: false)
    }

    func sendDecision(
        requestID: UUID,
        decision: String,
        reason: String?,
        updatedInput: [String: RemoteJSONValue]?
    ) async throws {
        let message = RemoteDecisionMessage(
            requestID: requestID,
            decision: decision,
            reason: reason,
            updatedInput: updatedInput
        )
        let data = try JSONEncoder().encode(message) + Data("\n".utf8)
        try stdinHandle?.write(contentsOf: data)
    }

    private func drainStdout(from handle: FileHandle) {
        do {
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                finishDisconnect(nil)
                return
            }
            stdoutBuffer.append(chunk)
            if self.stdoutBuffer.count > Self.maxStdoutBufferSize {
                Self.logger.error("stdoutBuffer overflow (\(self.stdoutBuffer.count) bytes), disconnecting endpoint=\(self.endpoint.id.uuidString, privacy: .public)")
                self.stdoutBuffer.removeAll(keepingCapacity: false)
                throw RemoteConnectorError.bufferOverflow
            }
            try processBufferedMessages()
        } catch {
            Self.logger.error(
                "Remote attach read loop failed endpoint=\(self.endpoint.id.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            finishDisconnect(error)
        }
    }

    private func processBufferedMessages() throws {
        while let newlineRange = stdoutBuffer.firstRange(of: Data([0x0A])) {
            let line = stdoutBuffer.subdata(in: 0..<newlineRange.lowerBound)
            stdoutBuffer.removeSubrange(0...newlineRange.lowerBound)
            guard !line.isEmpty else { continue }
            do {
                let message = try JSONDecoder().decode(RemoteInboundMessage.self, from: line)
                Task {
                    await self.onMessage(message)
                }
            } catch {
                Self.logger.error(
                    "Remote attach decode failed endpoint=\(self.endpoint.id.uuidString, privacy: .public) payload=\(Self.excerpt(String(decoding: line, as: UTF8.self)), privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
        }
    }

    private func finishDisconnect(_ error: Error?) {
        disconnectLock.lock()
        defer { disconnectLock.unlock() }
        guard !didFinishDisconnect else { return }
        didFinishDisconnect = true
        guard !suppressDisconnectCallback else { return }
        onDisconnect(error)
    }

    nonisolated private static func excerpt(_ value: String, limit: Int = 240) -> String {
        let normalized = value.replacingOccurrences(of: "\n", with: "\\n")
        guard normalized.count > limit else { return normalized }
        return String(normalized.prefix(limit)) + "…"
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

enum RemoteInboundMessage: Decodable {
    case hello(RemoteDaemonHello)
    case hookEvent(RemoteHookEventMessage)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(try RemoteDaemonHello(from: decoder))
        case "hook_event":
            self = .hookEvent(try RemoteHookEventMessage(from: decoder))
        default:
            throw RemoteConnectorError.invalidRemoteMessage
        }
    }
}

struct SSHExecutionResult {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

@MainActor
final class RemoteBridgeAssetResolver {
    private let fileManager = FileManager.default

    func resolveBinaryURL(for probe: RemoteHostProbe) async throws -> URL {
        switch probe.operatingSystem.lowercased() {
        case "darwin":
            guard let localURL = HookInstaller.remoteBridgeBinaryURL() else {
                throw RemoteConnectorError.localBridgeBinaryMissing
            }
            return localURL
        case "linux":
            return try await downloadLinuxBridge(for: probe.architecture)
        default:
            throw RemoteConnectorError.unsupportedRemotePlatform(
                "不支持的操作系统: \(probe.operatingSystem)"
            )
        }
    }

    private func downloadLinuxBridge(for architecture: String) async throws -> URL {
        guard let normalizedArchitecture = RemoteConnectorManager.normalizedLinuxBridgeArchitecture(architecture) else {
            throw RemoteConnectorError.unsupportedRemotePlatform(
                "不支持的 Linux 架构: \(architecture)"
            )
        }

        let binaryAssetName = RemoteConnectorManager.remoteLinuxBridgeBinaryAssetName(normalizedArchitecture: normalizedArchitecture)
        let archiveAssetName = RemoteConnectorManager.remoteLinuxBridgeArchiveAssetName(normalizedArchitecture: normalizedArchitecture)
        let legacyBinaryAssetName = RemoteConnectorManager.remoteLinuxBridgeLegacyBinaryAssetName(normalizedArchitecture: normalizedArchitecture)
        let legacyArchiveAssetName = RemoteConnectorManager.remoteLinuxBridgeLegacyArchiveAssetName(normalizedArchitecture: normalizedArchitecture)

        let cacheDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.wudanwu.pingisland")
            .appendingPathComponent("remote-bridge")
        try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let cachedBinaryURL = cacheDirectory.appendingPathComponent(binaryAssetName)
        if fileManager.fileExists(atPath: cachedBinaryURL.path) {
            return cachedBinaryURL
        }

        let cachedArchiveURL = cacheDirectory.appendingPathComponent(archiveAssetName)
        if fileManager.fileExists(atPath: cachedArchiveURL.path) {
            try extractLinuxBridgeArchive(
                archiveURL: cachedArchiveURL,
                expectedBinaryName: binaryAssetName,
                destinationURL: cachedBinaryURL
            )
            return cachedBinaryURL
        }

        guard let releaseURL = URL(string: "https://github.com/nicx519y/Ping-Island/releases/latest") else {
            throw RemoteConnectorError.remoteBridgeDownloadFailed("无法构建 GitHub Releases URL")
        }

        let releaseData = try await downloadData(from: releaseURL)
        guard let releaseJSON = try? JSONSerialization.jsonObject(with: releaseData) as? [String: Any],
              let assets = releaseJSON["assets"] as? [[String: Any]] else {
            throw RemoteConnectorError.remoteBridgeDownloadFailed("无法解析 GitHub Releases 响应")
        }

        for assetName in [archiveAssetName, binaryAssetName, legacyArchiveAssetName, legacyBinaryAssetName] {
            if let asset = assets.first(where: { ($0["name"] as? String) == assetName }),
               let downloadURLString = asset["browser_download_url"] as? String,
               let downloadURL = URL(string: downloadURLString) {
                let downloadedData = try await downloadData(from: downloadURL)

                if assetName.hasSuffix(".tar.gz") || assetName.hasSuffix(".zip") {
                    let tempArchiveURL = cacheDirectory.appendingPathComponent(assetName)
                    try downloadedData.write(to: tempArchiveURL)
                    try extractLinuxBridgeArchive(
                        archiveURL: tempArchiveURL,
                        expectedBinaryName: binaryAssetName,
                        destinationURL: cachedBinaryURL
                    )
                    try? fileManager.removeItem(at: tempArchiveURL)
                } else {
                    try downloadedData.write(to: cachedBinaryURL)
                    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cachedBinaryURL.path)
                }

                return cachedBinaryURL
            }
        }

        throw RemoteConnectorError.remoteBridgeDownloadFailed(
            "GitHub Release 中未找到架构 \(normalizedArchitecture) 的桥接二进制"
        )
    }

    private func downloadData(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw RemoteConnectorError.remoteBridgeDownloadFailed(
                "下载失败: HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"
            )
        }
        return data
    }

    private func extractLinuxBridgeArchive(
        archiveURL: URL,
        expectedBinaryName: String,
        destinationURL: URL
    ) throws {
        let tempExtractDir = archiveURL.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: tempExtractDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempExtractDir) }

        let tarProcess = Process()
        tarProcess.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tarProcess.arguments = ["xzf", archiveURL.path, "-C", tempExtractDir.path]
        try tarProcess.run()
        tarProcess.waitUntilExit()

        guard tarProcess.terminationStatus == 0 else {
            throw RemoteConnectorError.remoteBridgeDownloadFailed("解压桥接归档失败")
        }

        guard let extractedBinaryURL = extractedBinaryURL(named: expectedBinaryName, inside: tempExtractDir) else {
            throw RemoteConnectorError.remoteBridgeDownloadFailed(
                "归档中未找到预期的二进制文件: \(expectedBinaryName)"
            )
        }
        try fileManager.moveItem(at: extractedBinaryURL, to: destinationURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destinationURL.path)
    }

    private func extractedBinaryURL(named expectedBinaryName: String, inside directory: URL) -> URL? {
        guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }

        for case let candidate as URL in enumerator {
            if candidate.lastPathComponent == expectedBinaryName {
                return candidate
            }
        }
        return nil
    }
}
