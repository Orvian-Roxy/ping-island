//
//  HookInstaller.swift
//  PingIsland
//
//  Installs and manages hook integrations for supported clients.
//

import AppKit
import Foundation

struct HookInstaller {
    struct QoderCLIHookRefreshStatus: Equatable, Sendable {
        let version: String
        let minimumVersion: String
    }

    struct BridgeHealthStatus: Equatable {
        let isHealthy: Bool
        let message: String
    }

    private static let preferredTargetsDefaultsKey = "HookInstaller.preferredTargets.v1"
    private static let eventSelectionsDefaultsKey = "HookInstaller.eventSelections.v1"
    private static let qoderMigrationDefaultsKey = "HookInstaller.preferredTargets.qoder-default.v1"
    private static let qoderWorkMigrationDefaultsKey = "HookInstaller.preferredTargets.qoderwork-default.v1"
    private static let installedVersionDefaultsKey = "HookInstaller.installedVersion.v1"
    private static let firstLaunchDefaultsKey = "HookInstaller.isFirstLaunch.v1"
    private static let versionMetadataDefaultsKey = "HookInstaller.versionMetadata.v1"
    private static let qoderCLIClaudeHooksMinimumVersion = "0.2.5"
    private static let qoderCLIExecutableRelativePath = ".local/bin/qodercli"
    private static let supportDirectoryName = ".ping-island"
    private static let bridgeLauncherName = "ping-island-bridge"
    private static let bridgeBinaryName = "PingIslandBridge"
    private static let legacyBridgeBinaryName = "IslandBridge"
    private static let statusLineScriptName = "island-statusline"
#if APP_STORE
    private static let appStoreHookDirectoryBookmarkDefaultsKey = "HookInstaller.appStoreHookDirectoryBookmark.v1"
#endif

    private struct VersionMetadata: Codable {
        let version: String
        let build: String
        let installedAt: String
        let previousVersion: String

        var dictionaryValue: [String: Any] {
            [
                "version": version,
                "build": build,
                "installedAt": installedAt,
                "previousVersion": previousVersion
            ]
        }
    }

    private static func decodeValue<T: Decodable>(_ type: T.Type, from defaults: UserDefaults, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else {
            return nil
        }

        return try? JSONDecoder().decode(type, from: data)
    }

    private static func persistValue<T: Encodable>(_ value: T?, defaults: UserDefaults, key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }

        guard let data = try? JSONEncoder().encode(value) else {
            return
        }

        defaults.set(data, forKey: key)
    }

    private static var defaultPreferredTargets: Set<String> {
        Set(
            ClientProfileRegistry.managedHookProfiles
                .filter { $0.defaultEnabled && canManage($0) }
                .map(\.id)
        )
    }

    /// Install managed hooks for preferred clients on app launch.
    static func installIfNeeded(
        markPresentationOnboardingPending: (() -> Void)? = nil,
        markHookInstallOnboardingPending: (() -> Void)? = nil
    ) {
        // Check if this is first launch and perform auto-integration
        let isFirstLaunch = checkAndMarkFirstLaunch(
            markPresentationOnboardingPending: markPresentationOnboardingPending
        )

#if APP_STORE
        if isFirstLaunch {
            if let markHookInstallOnboardingPending {
                markHookInstallOnboardingPending()
            } else {
                UserDefaults.standard.set(true, forKey: AppSettingsDefaultKeys.hookInstallOnboardingPending)
            }
        }
        updateVersionMetadata()
        return
#else
        let qoderCLISupportsClaudeHooks = qoderCLIUsesClaudeCompatibleHooks()
        var preferredTargets = preferredTargets()
        if qoderCLISupportsClaudeHooks,
           let qoderCLIProfile = ClientProfileRegistry.managedHookProfile(id: "qoder-cli-hooks") {
            preferredTargets.insert(qoderCLIProfile.id)
            persistPreferredTargets(preferredTargets)
        }

        installBridgeLauncherIfNeeded()
        removeLegacyTraeHooks()

        if isFirstLaunch {
            // Defer auto-install of default-enabled profiles to the first-run welcome
            // sheet so the user can choose between defaults and a customized selection.
            if let markHookInstallOnboardingPending {
                markHookInstallOnboardingPending()
            } else {
                UserDefaults.standard.set(true, forKey: AppSettingsDefaultKeys.hookInstallOnboardingPending)
            }
            updateVersionMetadata()
            return
        }

        for profile in ClientProfileRegistry.managedHookProfiles {
            let canManageProfile = canManage(profile)
                || (profile.id == "qoder-cli-hooks" && qoderCLISupportsClaudeHooks)
            if preferredTargets.contains(profile.id) && canManageProfile {
                install(profile, persistPreference: false, bypassAvailabilityCheck: !canManage(profile))
            } else {
                uninstall(profile, persistPreference: false)
            }
        }

        // Update version metadata after installation
        updateVersionMetadata()
#endif
    }

    /// Run the default first-run install for every defaultEnabled profile.
    static func performFirstRunDefaultInstall() {
        let qoderCLISupportsClaudeHooks = qoderCLIUsesClaudeCompatibleHooks()
        installBridgeLauncherIfNeeded()
        for profile in ClientProfileRegistry.managedHookProfiles where profile.defaultEnabled {
            let canManageProfile = canManage(profile)
                || (profile.id == "qoder-cli-hooks" && qoderCLISupportsClaudeHooks)
            guard canManageProfile else { continue }
            install(profile, persistPreference: true, bypassAvailabilityCheck: !canManage(profile))
        }
    }

#if APP_STORE
    @discardableResult
    static func restoreAppStoreHookDirectoryAuthorizationIfAvailable() -> Bool {
        guard appStoreAuthorizedHookDirectory == nil else {
            return true
        }

        guard let bookmarkData = UserDefaults.standard.data(forKey: appStoreHookDirectoryBookmarkDefaultsKey) else {
            return false
        }

        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            guard url.standardizedFileURL == UserHomeDirectoryResolver
                .hookConfigurationHomeDirectory
                .standardizedFileURL else {
                UserDefaults.standard.removeObject(forKey: appStoreHookDirectoryBookmarkDefaultsKey)
                return false
            }

            activateAppStoreHookDirectory(url)
            if isStale {
                persistAppStoreHookDirectoryBookmark(url)
            }
            return true
        } catch {
            UserDefaults.standard.removeObject(forKey: appStoreHookDirectoryBookmarkDefaultsKey)
            return false
        }
    }

    @discardableResult
    static func performFirstRunDefaultInstallWithUserAuthorization() -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        performFirstRunDefaultInstall()
        return true
    }

    @discardableResult
    static func installWithUserAuthorization(_ profile: ManagedHookClientProfile) -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        install(profile)
        return isInstalled(profile)
    }

    @discardableResult
    static func installWithUserAuthorization(
        _ profile: ManagedHookClientProfile,
        selection: HookInstallSelection
    ) -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        install(profile, selection: selection)
        return isInstalled(profile)
    }

    @discardableResult
    static func reinstallWithUserAuthorization(_ profile: ManagedHookClientProfile) -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        reinstall(profile)
        return isInstalled(profile)
    }

    @discardableResult
    static func reinstallWithUserAuthorization(
        _ profile: ManagedHookClientProfile,
        selection: HookInstallSelection
    ) -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        saveSelection(selection, for: profile)
        reinstall(profile)
        return isInstalled(profile)
    }

    static func uninstallWithUserAuthorization(_ profile: ManagedHookClientProfile) -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        uninstall(profile)
        return true
    }

    static func uninstallAllWithUserAuthorization() -> Bool {
        guard requestAppStoreHookDirectoryAuthorization() else {
            return false
        }
        uninstall()
        return true
    }

    private static func requestAppStoreHookDirectoryAuthorization() -> Bool {
        if restoreAppStoreHookDirectoryAuthorizationIfAvailable() {
            return true
        }

        let homeDirectory = UserHomeDirectoryResolver.hookConfigurationHomeDirectory
        let panel = NSOpenPanel()
        panel.title = AppLocalization.string("授权 Hooks 配置目录")
        panel.message = AppLocalization.string("Mac App Store 版本需要你手动授权用户主目录，之后才能写入 Claude、Codex 等客户端的 Hooks 配置。")
        panel.prompt = AppLocalization.string("授权并继续")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = homeDirectory

        guard panel.runModal() == .OK,
              let selectedURL = panel.url else {
            return false
        }

        guard selectedURL.standardizedFileURL == homeDirectory.standardizedFileURL else {
            let alert = NSAlert()
            alert.messageText = AppLocalization.string("请选择用户主目录")
            alert.informativeText = AppLocalization.string("为了同时写入 ~/.claude、~/.codex 等多个客户端配置，请授权你的用户主目录。")
            alert.addButton(withTitle: AppLocalization.string("好"))
            alert.runModal()
            return false
        }

        activateAppStoreHookDirectory(selectedURL)
        persistAppStoreHookDirectoryBookmark(selectedURL)
        return true
    }

    private static func activateAppStoreHookDirectory(_ url: URL) {
        let standardizedURL = url.standardizedFileURL
        let didStartAccess = standardizedURL.startAccessingSecurityScopedResource()
        appStoreAuthorizedHookDirectory = standardizedURL
        if didStartAccess,
           !appStoreSecurityScopedHookDirectories.contains(where: {
               $0.standardizedFileURL == standardizedURL
           }) {
            appStoreSecurityScopedHookDirectories.append(standardizedURL)
        }
    }

    private static func persistAppStoreHookDirectoryBookmark(_ url: URL) {
        guard let bookmarkData = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else {
            return
        }
        UserDefaults.standard.set(bookmarkData, forKey: appStoreHookDirectoryBookmarkDefaultsKey)
    }

    private static var appStoreAuthorizedHookDirectory: URL?
    private static var appStoreSecurityScopedHookDirectories: [URL] = []
#endif

    static func defaultEnabledManageableProfiles() -> [ManagedHookClientProfile] {
        let qoderCLISupportsClaudeHooks = qoderCLIUsesClaudeCompatibleHooks()
        return ClientProfileRegistry.managedHookProfiles.filter { profile in
            guard profile.defaultEnabled else { return false }
            return canManage(profile)
                || (profile.id == "qoder-cli-hooks" && qoderCLISupportsClaudeHooks)
        }
    }

    @MainActor
    static func bridgeHealthStatus() -> BridgeHealthStatus {
        installBridgeLauncherIfNeeded()

        let launcherURL = islandSupportDirectory()
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent(bridgeLauncherName)
        guard FileManager.default.isExecutableFile(atPath: launcherURL.path) else {
            return BridgeHealthStatus(
                isHealthy: false,
                message: AppLocalization.string("Bridge launcher 未安装或不可执行")
            )
        }

        guard preferredBridgeBinaryURL() != nil else {
            return BridgeHealthStatus(
                isHealthy: false,
                message: AppLocalization.string("PingIslandBridge 二进制缺失")
            )
        }

        guard launcherContainsCurrentRuntimeEnvironment(launcherURL) else {
            return BridgeHealthStatus(
                isHealthy: false,
                message: AppLocalization.string("Bridge launcher 需要重新安装以写入 App Store 沙箱路径")
            )
        }

        let socketPath = BridgeRuntimePaths.socketPath
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return BridgeHealthStatus(
                isHealthy: false,
                message: AppLocalization.string("Bridge 监听尚未启动，请保持 Ping Island 正在运行后重试")
            )
        }

        guard runBridgeLauncherHealthCheck(launcherURL) else {
            return BridgeHealthStatus(
                isHealthy: false,
                message: AppLocalization.string("Bridge launcher 自检失败，请重启 Ping Island 后重新安装 Hooks")
            )
        }

        return BridgeHealthStatus(
            isHealthy: true,
            message: AppLocalization.string("Bridge 链路正常，Hooks 事件可转发到当前 App")
        )
    }

    /// Check if this is the first launch and mark as installed
    static func checkAndMarkFirstLaunch(
        defaults: UserDefaults = .standard,
        markPresentationOnboardingPending: (() -> Void)? = nil
    ) -> Bool {

        // Check if we've already recorded a version
        if defaults.string(forKey: installedVersionDefaultsKey) != nil {
            return false
        }

        // First launch - mark it
        defaults.set(true, forKey: firstLaunchDefaultsKey)
        if let markPresentationOnboardingPending {
            markPresentationOnboardingPending()
        } else {
            defaults.set(true, forKey: AppSettingsDefaultKeys.presentationModeOnboardingPending)
        }
        return true
    }

    /// Update version metadata for tracking updates
    private static func updateVersionMetadata() {
        let defaults = UserDefaults.standard
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"

        let versionMetadata = VersionMetadata(
            version: currentVersion,
            build: currentBuild,
            installedAt: ISO8601DateFormatter().string(from: Date()),
            previousVersion: defaults.string(forKey: installedVersionDefaultsKey) ?? ""
        )

        defaults.set(currentVersion, forKey: installedVersionDefaultsKey)
        persistValue(versionMetadata, defaults: defaults, key: versionMetadataDefaultsKey)
    }

    /// Get the installed version metadata
    static func getVersionMetadata() -> [String: Any]? {
        let defaults = UserDefaults.standard

        if let metadata = decodeValue(VersionMetadata.self, from: defaults, key: versionMetadataDefaultsKey) {
            return metadata.dictionaryValue
        }

        guard let legacyMetadata = defaults.dictionary(forKey: versionMetadataDefaultsKey) else {
            return nil
        }

        guard let version = legacyMetadata["version"] as? String,
              let build = legacyMetadata["build"] as? String,
              let installedAt = legacyMetadata["installedAt"] as? String,
              let previousVersion = legacyMetadata["previousVersion"] as? String else {
            return legacyMetadata
        }

        let metadata = VersionMetadata(
            version: version,
            build: build,
            installedAt: installedAt,
            previousVersion: previousVersion
        )
        persistValue(metadata, defaults: defaults, key: versionMetadataDefaultsKey)
        return metadata.dictionaryValue
    }

    /// Check if this is a fresh install (never installed before)
    static func isFreshInstall() -> Bool {
        return UserDefaults.standard.string(forKey: installedVersionDefaultsKey) == nil
    }

    /// Get the current installed version
    static func getInstalledVersion() -> String? {
        return UserDefaults.standard.string(forKey: installedVersionDefaultsKey)
    }

    static func install(_ profile: ManagedHookClientProfile) {
        install(profile, persistPreference: true)
    }

    static func install(_ profile: ManagedHookClientProfile, selection: HookInstallSelection) {
        if profile.supportsEventSelection {
            saveSelection(selection, for: profile)
        }
        install(profile, persistPreference: true)
    }

    static func loadSelection(for profile: ManagedHookClientProfile) -> HookInstallSelection {
        guard profile.supportsEventSelection else {
            return HookInstallSelection.defaultSelection(for: profile)
        }
        guard let stored = UserDefaults.standard.dictionary(forKey: eventSelectionsDefaultsKey) as? [String: [String]],
              let names = stored[profile.id] else {
            return HookInstallSelection.defaultSelection(for: profile)
        }
        let validNames = Set(profile.events.map(\.name))
        let filtered = Set(names).intersection(validNames)
        guard !filtered.isEmpty else {
            return HookInstallSelection.defaultSelection(for: profile)
        }
        return HookInstallSelection(enabledEventNames: filtered)
    }

    static func saveSelection(_ selection: HookInstallSelection, for profile: ManagedHookClientProfile) {
        var stored = (UserDefaults.standard.dictionary(forKey: eventSelectionsDefaultsKey) as? [String: [String]]) ?? [:]
        stored[profile.id] = Array(selection.enabledEventNames).sorted()
        UserDefaults.standard.set(stored, forKey: eventSelectionsDefaultsKey)
    }

    private static func effectiveEvents(for profile: ManagedHookClientProfile) -> [HookInstallEventDescriptor] {
        guard profile.supportsEventSelection else { return profile.events }
        return loadSelection(for: profile).filteredEvents(for: profile)
    }

    static func createTemporarySettingsFile(for profileID: String) -> URL? {
        guard let profile = ClientProfileRegistry.managedHookProfile(id: profileID) else {
            return nil
        }

        installBridgeLauncherIfNeeded()

        let directory = islandSupportDirectory()
            .appendingPathComponent("tmp", isDirectory: true)
            .appendingPathComponent("native-runtime-hooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fileURL = directory.appendingPathComponent("\(profile.id)-\(UUID().uuidString).json")
        let command = bridgeCommand(source: profile.bridgeSource, extraArguments: profile.bridgeExtraArguments)
        var hooks: [String: Any] = [:]
        for event in effectiveEvents(for: profile) {
            hooks[event.name] = makeHookEntries(command: command, event: event)
        }
        writeJSONObject(["hooks": hooks], to: fileURL)
        return fileURL
    }

    static func removeTemporarySettingsFile(at url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func reinstall(_ profile: ManagedHookClientProfile) {
        uninstall(profile, persistPreference: false)
        install(profile, persistPreference: true)
    }

    static func uninstall(_ profile: ManagedHookClientProfile) {
        uninstall(profile, persistPreference: true)
    }

    /// Check if any managed hooks are currently installed.
    static func isInstalled() -> Bool {
        ClientProfileRegistry.managedHookProfiles.contains { isInstalled($0) }
    }

    static func isInstalled(_ profile: ManagedHookClientProfile) -> Bool {
        switch profile.installationKind {
        case .jsonHooks:
            return profile.configurationURLs.contains { containsManagedHooks(at: $0, profile: profile) }
        case .pluginFile:
            return profile.configurationURLs.contains { containsManagedPlugin(at: $0, profile: profile) }
                && isManagedPluginEnabled(profile)
        case .pluginDirectory:
            return profile.configurationURLs.contains { containsManagedPluginDirectory(at: $0, profile: profile) }
        case .hookDirectory:
            return profile.configurationURLs.contains { containsManagedHookDirectory(at: $0, profile: profile) }
                && isInternalHookEnabled(profile)
        case .tomlHooks:
            return profile.configurationURLs.contains { containsManagedTOMLHooks(at: $0) }
        }
    }

    /// Uninstall hooks for all managed targets.
    static func uninstall() {
        for profile in ClientProfileRegistry.managedHookProfiles {
            uninstall(profile, persistPreference: false)
        }
        persistPreferredTargets(Set<String>())
    }

    private static func install(
        _ profile: ManagedHookClientProfile,
        persistPreference: Bool,
        bypassAvailabilityCheck: Bool = false
    ) {
        if persistPreference {
            var targets = preferredTargets()
            targets.insert(profile.id)
            persistPreferredTargets(targets)
        }

        guard bypassAvailabilityCheck || canManage(profile) else {
            return
        }

        installBridgeLauncherIfNeeded()
        switch profile.installationKind {
        case .jsonHooks:
            for url in installationTargets(for: profile) {
                updateHooks(at: url, profile: profile)
            }
        case .pluginFile:
            for url in installationTargets(for: profile) {
                writeManagedPlugin(at: url, profile: profile)
            }
            setManagedPluginEnabled(true, for: profile)
        case .pluginDirectory:
            for url in installationTargets(for: profile) {
                writeManagedPluginDirectory(at: url, profile: profile)
            }
        case .hookDirectory:
            for url in installationTargets(for: profile) {
                writeManagedHookDirectory(at: url, profile: profile)
            }
            setInternalHookEnabled(true, for: profile)
        case .tomlHooks:
            for url in installationTargets(for: profile) {
                updateTOMLHooks(at: url, profile: profile)
            }
        }

        if profile.id == "qwen-code-hooks" {
            applyQwenAskUserQuestionCompatibilityPatchIfNeeded()
        } else if profile.id == "codebuddy-cli-hooks" {
            applyCodeBuddyCLIAskUserQuestionCompatibilityPatchIfNeeded()
        }
    }

    private static func uninstall(_ profile: ManagedHookClientProfile, persistPreference: Bool) {
        if persistPreference {
            var targets = preferredTargets()
            targets.remove(profile.id)
            persistPreferredTargets(targets)
        }

        switch profile.installationKind {
        case .jsonHooks:
            for url in profile.configurationURLs {
                removeManagedHooks(at: url, profile: profile)
            }
        case .pluginFile:
            for url in profile.configurationURLs {
                removeManagedPlugin(at: url, profile: profile)
            }
            setManagedPluginEnabled(false, for: profile)
        case .pluginDirectory:
            for url in profile.configurationURLs {
                removeManagedPluginDirectory(at: url, profile: profile)
            }
        case .hookDirectory:
            for url in profile.configurationURLs {
                removeManagedHookDirectory(at: url, profile: profile)
            }
            setInternalHookEnabled(false, for: profile)
        case .tomlHooks:
            for url in profile.configurationURLs {
                removeManagedTOMLHooks(at: url)
            }
        }
    }

    private static func canManage(_ profile: ManagedHookClientProfile) -> Bool {
        if profile.id == "qoder-cli-hooks" {
            return qoderCLIUsesClaudeCompatibleHooks()
        }

        return profile.alwaysVisibleInSettings
            || ClientAppLocator.isInstalled(bundleIdentifiers: profile.localAppBundleIdentifiers)
    }

    static func qoderCLIHookRefreshStatus() -> QoderCLIHookRefreshStatus? {
        guard let version = qoderCLIInstalledVersion(),
              qoderCLIClaudeHooksSupported(version: version) else {
            return nil
        }

        return QoderCLIHookRefreshStatus(
            version: version,
            minimumVersion: qoderCLIClaudeHooksMinimumVersion
        )
    }

    private static func qoderCLIUsesClaudeCompatibleHooks() -> Bool {
        qoderCLIHookRefreshStatus() != nil
    }

    static func qoderCLIClaudeHooksSupported(version: String) -> Bool {
        compareSemanticVersions(version, qoderCLIClaudeHooksMinimumVersion) != .orderedAscending
    }

    private static func qoderCLIInstalledVersion() -> String? {
        guard let executableURL = qoderCLIExecutableURL(),
              FileManager.default.isExecutableFile(atPath: executableURL.path),
              let output = runProcessOutput(executableURL.path, arguments: ["-v"]) else {
            return nil
        }

        return qoderCLIVersion(from: output)
    }

    static func qoderCLIExecutableURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        homeDirectory.appendingPathComponent(qoderCLIExecutableRelativePath, isDirectory: false)
    }

    private static func runProcessOutput(
        _ executable: String,
        arguments: [String],
        timeout: DispatchTimeInterval = .seconds(2)
    ) -> String? {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { _ in
            finished.signal()
        }

        do {
            try process.run()
            guard finished.wait(timeout: .now() + timeout) == .success else {
                if process.isRunning {
                    process.terminate()
                }
                return nil
            }
            guard process.terminationStatus == 0 else { return nil }
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            return [
                String(data: data, encoding: .utf8),
                String(data: errorData, encoding: .utf8)
            ]
            .compactMap { $0 }
            .joined(separator: "\n")
        } catch {
            return nil
        }
    }

    static func qoderCLIVersion(from output: String) -> String? {
        let pattern = #"(?<!\d)(\d+(?:\.\d+){1,3})(?:[-+][0-9A-Za-z.-]+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = regex.firstMatch(in: output, range: range),
              let versionRange = Range(match.range(at: 1), in: output) else {
            return nil
        }
        return String(output[versionRange])
    }

    static func compareSemanticVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsComponents = numericVersionComponents(lhs)
        let rhsComponents = numericVersionComponents(rhs)
        let count = max(lhsComponents.count, rhsComponents.count)

        for index in 0..<count {
            let lhsValue = index < lhsComponents.count ? lhsComponents[index] : 0
            let rhsValue = index < rhsComponents.count ? rhsComponents[index] : 0
            if lhsValue < rhsValue { return .orderedAscending }
            if lhsValue > rhsValue { return .orderedDescending }
        }

        return .orderedSame
    }

    private static func numericVersionComponents(_ version: String) -> [Int] {
        version.split(separator: ".").map { component in
            let numericPrefix = component.prefix { $0.isNumber }
            return Int(numericPrefix) ?? 0
        }
    }

    private static func preferredTargets() -> Set<String> {
        guard let values = UserDefaults.standard.stringArray(forKey: preferredTargetsDefaultsKey) else {
            return defaultPreferredTargets
        }

        var targets = Set(values.compactMap { value in
            ClientProfileRegistry.managedHookProfile(id: value)?.id
        })

        if !UserDefaults.standard.bool(forKey: qoderMigrationDefaultsKey) {
            if let qoderProfile = ClientProfileRegistry.managedHookProfile(id: "qoder-hooks"),
               canManage(qoderProfile) {
                targets.insert(qoderProfile.id)
                persistPreferredTargets(targets)
            }
            UserDefaults.standard.set(true, forKey: qoderMigrationDefaultsKey)
        }

        if !UserDefaults.standard.bool(forKey: qoderWorkMigrationDefaultsKey) {
            if let qoderWorkProfile = ClientProfileRegistry.managedHookProfile(id: "qoderwork-hooks"),
               canManage(qoderWorkProfile) {
                targets.insert(qoderWorkProfile.id)
                persistPreferredTargets(targets)
            }
            UserDefaults.standard.set(true, forKey: qoderWorkMigrationDefaultsKey)
        }

        return targets.isEmpty ? [] : targets
    }

    private static func persistPreferredTargets(_ targets: Set<String>) {
        let values = targets.sorted()
        UserDefaults.standard.set(values, forKey: preferredTargetsDefaultsKey)
    }

    private static func installationTargets(for profile: ManagedHookClientProfile) -> [URL] {
        let existingTargets = profile.configurationURLs.filter { url in
            let fileManager = FileManager.default
            return fileManager.fileExists(atPath: url.path)
                || fileManager.fileExists(atPath: url.deletingLastPathComponent().path)
        }

        return existingTargets.isEmpty ? [profile.primaryConfigurationURL] : existingTargets
    }

    private static func isInternalHookEnabled(_ profile: ManagedHookClientProfile) -> Bool {
        guard let url = profile.activationConfigurationURL,
              let entryName = profile.activationEntryName,
              let data = try? Data(contentsOf: url) else {
            return false
        }
        return isInternalHookEnabled(existingData: data, entryName: entryName)
    }

    private static func isManagedPluginEnabled(_ profile: ManagedHookClientProfile) -> Bool {
        managedPluginActivationConfigurationURLs(for: profile).contains { url in
            guard let data = try? Data(contentsOf: url) else {
                return false
            }
            return isManagedPluginEnabled(
                existingData: data,
                pluginURL: profile.primaryConfigurationURL
            )
        }
    }

    private static func setInternalHookEnabled(_ enabled: Bool, for profile: ManagedHookClientProfile, customConfigURL: URL? = nil) {
        guard let entryName = profile.activationEntryName else {
            return
        }

        let url = customConfigURL ?? profile.activationConfigurationURL
        guard let url else {
            return
        }

        let existingData = try? Data(contentsOf: url)
        let data = updatedInternalHookConfigurationData(
            existingData: existingData,
            entryName: entryName,
            installing: enabled
        )
        writeData(data, to: url)
    }

    private static func setManagedPluginEnabled(
        _ enabled: Bool,
        for profile: ManagedHookClientProfile,
        customConfigURL: URL? = nil,
        pluginURL: URL? = nil
    ) {
        let pluginURL = pluginURL ?? profile.primaryConfigurationURL
        let urls = managedPluginActivationConfigurationURLs(
            for: profile,
            customConfigURL: customConfigURL
        )
        guard !urls.isEmpty else {
            return
        }

        let targetURLs = enabled ? [urls[0]] : urls
        for url in targetURLs {
            let existingData = try? Data(contentsOf: url)
            let data = updatedConfigurationData(
                existingData: existingData,
                profile: profile,
                customCommand: "",
                installing: enabled,
                pluginURL: pluginURL
            )
            writeData(data, to: url)
        }
    }

    private static func managedPluginActivationConfigurationURLs(
        for profile: ManagedHookClientProfile,
        customConfigURL: URL? = nil
    ) -> [URL] {
        guard let primaryURL = customConfigURL ?? profile.activationConfigurationURL else {
            return []
        }

        guard profile.id == "opencode-hooks" else {
            return [primaryURL]
        }

        // OpenCode 1.14 still reads legacy config.json, but current docs name opencode.json as the global config.
        let legacyURL = primaryURL.deletingLastPathComponent().appendingPathComponent("config.json")
        if legacyURL.standardizedFileURL == primaryURL.standardizedFileURL {
            return [primaryURL]
        }
        return [primaryURL, legacyURL]
    }

    private static func removeLegacyTraeHooks() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let legacyPaths = [
            "Library/Application Support/Trae/User/settings.json",
            "Library/Application Support/Trae CN/User/settings.json",
            ".trae/settings.json"
        ]

        for path in legacyPaths {
            let url = path
                .split(separator: "/")
                .reduce(home) { partialURL, component in
                    partialURL.appendingPathComponent(String(component))
                }
            removeManagedHooks(at: url)
        }
    }

    private static func removeManagedHooks(at url: URL, profile: ManagedHookClientProfile? = nil) {
        guard let data = try? Data(contentsOf: url),
              var json = HookConfigParser.parseJSONObject(from: data),
              var hooks = json["hooks"] as? [String: Any] else {
            return
        }

        for (event, value) in hooks {
            if var entries = value as? [[String: Any]] {
                entries.removeAll { entry in
                    isIslandManagedHookEntry(entry, for: profile)
                }

                if entries.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = entries
                }
            }
        }

        if hooks.isEmpty {
            json.removeValue(forKey: "hooks")
        } else {
            json["hooks"] = hooks
        }

        if isManagedStatusLine(json["statusLine"] as? [String: Any]) {
            json.removeValue(forKey: "statusLine")
        }
        writeJSONObject(json, to: url)
    }

    private static func containsManagedTOMLHooks(at url: URL) -> Bool {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        return TOMLHookConfigParser.containsManagedHooks(content)
    }

    private static func updateTOMLHooks(at url: URL, profile: ManagedHookClientProfile) {
        let command = bridgeCommand(source: profile.bridgeSource, extraArguments: profile.bridgeExtraArguments)
        let existingContent = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let segments = TOMLHookConfigParser.parse(existingContent)
        let newHooks = effectiveEvents(for: profile).map { event -> TOMLHookConfigParser.TOMLHookEntry in
            let matcher = event.templates.first.map { template -> String in
                switch template {
                case .plain, .direct: return ""
                case .matcher(let value): return value
                }
            } ?? ""
            let timeout = event.timeout
            return TOMLHookConfigParser.TOMLHookEntry(
                event: event.name,
                command: command,
                matcher: matcher,
                timeout: timeout
            )
        }
        let updatedContent = TOMLHookConfigParser.rebuild(segments: segments, newHooks: newHooks)
        try? updatedContent.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func removeManagedTOMLHooks(at url: URL) {
        guard let existingContent = try? String(contentsOf: url, encoding: .utf8) else {
            return
        }
        let segments = TOMLHookConfigParser.parse(existingContent)
        let updatedContent = TOMLHookConfigParser.rebuild(segments: segments, newHooks: [])
        try? updatedContent.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func installBridgeLauncherIfNeeded() {
        let binDirectory = islandSupportDirectory()
            .appendingPathComponent("bin", isDirectory: true)
        let launcherURL = binDirectory.appendingPathComponent(bridgeLauncherName)

        BridgeRuntimePaths.prepareRuntimeDirectory()
        try? FileManager.default.createDirectory(
            at: binDirectory,
            withIntermediateDirectories: true
        )

        installBridgeBinaryIfNeeded(in: binDirectory)
        installStatusLineScript(in: binDirectory)

        let bundleBridge = (Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent(bridgeBinaryName)
            .path) ?? ""
        let legacyBundleBridge = (Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent(legacyBridgeBinaryName)
            .path) ?? ""

        let environmentExports = BridgeRuntimePaths.launcherEnvironment
            .sorted { $0.key < $1.key }
            .map { key, value in
                "export \(key)=\(shellQuoted(value))"
            }
            .joined(separator: "\n")

        let script = """
        #!/bin/zsh
        \(environmentExports)

        SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
        candidates=(
          "$SCRIPT_DIR/\(bridgeBinaryName)"
          "$SCRIPT_DIR/\(legacyBridgeBinaryName)"
          "\(bundleBridge)"
          "\(legacyBundleBridge)"
        )

        for candidate in "${candidates[@]}"; do
          if [ -n "$candidate" ] && [ -x "$candidate" ]; then
            exec "$candidate" "$@"
          fi
        done

        echo "\(bridgeBinaryName) binary not found" >&2
        exit 127
        """

        if let existingData = try? Data(contentsOf: launcherURL),
           existingData == Data(script.utf8) {
            return
        }

        try? Data(script.utf8).write(to: launcherURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: launcherURL.path
        )
    }

    private static func launcherContainsCurrentRuntimeEnvironment(_ launcherURL: URL) -> Bool {
        guard let content = try? String(contentsOf: launcherURL, encoding: .utf8) else {
            return false
        }

        return BridgeRuntimePaths.launcherEnvironment.allSatisfy { key, value in
            content.contains("export \(key)=") && content.contains(shellQuoted(value))
        }
    }

    private static func runBridgeLauncherHealthCheck(_ launcherURL: URL) -> Bool {
        let process = Process()
        process.executableURL = launcherURL
        process.arguments = ["--mode", "health-check"]

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = Pipe()

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            finished.signal()
        }

        do {
            try process.run()
        } catch {
            return false
        }

        guard finished.wait(timeout: .now() + 2) == .success else {
            process.terminate()
            return false
        }

        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(decoding: outputData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && output == "ok"
    }

    private static func installStatusLineScript(in binDirectory: URL) {
        let scriptURL = binDirectory.appendingPathComponent(statusLineScriptName)
        let script = """
        #!/bin/bash
        input=$(cat)
        _rl=$(echo "$input" | jq -c '.rate_limits // empty' 2>/dev/null)
        [ -n "$_rl" ] && printf '%s\\n' "$_rl" > /tmp/island-rate-limits.json
        echo "$input" | jq -r 'if .model.display_name then "[\\(.model.display_name)] \\(.context_window.used_percentage // 0)% context" else empty end' 2>/dev/null
        """

        try? Data(script.utf8).write(to: scriptURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )
    }

    private static func installBridgeBinaryIfNeeded(in binDirectory: URL) {
        guard let bundledBridgeURL = preferredBridgeBinaryURL() else {
            return
        }

        let destinationURL = binDirectory.appendingPathComponent(bridgeBinaryName)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            let matchesExistingBinary =
                (try? Data(contentsOf: bundledBridgeURL)) == (try? Data(contentsOf: destinationURL))
            if matchesExistingBinary == true {
                return
            }

            try? FileManager.default.removeItem(at: destinationURL)
        }

        try? FileManager.default.copyItem(at: bundledBridgeURL, to: destinationURL)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: destinationURL.path
        )
    }

    private static func preferredBridgeBinaryURL() -> URL? {
        let candidates = [
            Bundle.main.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent(bridgeBinaryName),
            URL(fileURLWithPath: "/Users/ping-island/Island/Prototype/.build/debug/\(bridgeBinaryName)")
        ]
        .compactMap { $0 }
        .filter { FileManager.default.isReadableFile(atPath: $0.path) }

        guard !candidates.isEmpty else {
            return nil
        }

        return candidates.max { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return lhsDate < rhsDate
        }
    }

    private static func applyQwenAskUserQuestionCompatibilityPatchIfNeeded() {
        guard let cliURL = qwenCLIEntryPointURL(),
              let source = try? String(contentsOf: cliURL, encoding: .utf8),
              let patched = patchedQwenCLISourceIfNeeded(source),
              patched != source else {
            return
        }

        try? patched.write(to: cliURL, atomically: true, encoding: .utf8)
    }

    private static func qwenCLIEntryPointURL() -> URL? {
        commandEntryPointURL(named: "qwen")
    }

    static func patchedQwenCLISourceIfNeeded(_ source: String) -> String? {
        let marker = #"const hookAnswerPayload = confirmationDetails.type === "ask_user_question""#
        if source.contains(marker) {
            return source
        }

        let patterns: [(pattern: String, replacement: String)] = [
            (
                #"(\s+if \(hookResult\.updatedInput && typeof reqInfo\.args === "object"\) \{\s+this\.setArgsInternal\(reqInfo\.callId, hookResult\.updatedInput\);\s+\}\s+)await confirmationDetails\.onConfirm\(ToolConfirmationOutcome\.ProceedOnce\);"#,
                """
                $1const hookAnswerPayload = confirmationDetails.type === "ask_user_question" && hookResult.updatedInput && typeof hookResult.updatedInput === "object" && "answers" in hookResult.updatedInput ? { answers: hookResult.updatedInput.answers } : void 0;
                $1await confirmationDetails.onConfirm(ToolConfirmationOutcome.ProceedOnce, hookAnswerPayload);
                """
            ),
            (
                #"(\s+if \(hookResult\.updatedInput\) \{\s+args2 = hookResult\.updatedInput;\s+invocation\.params = hookResult\.updatedInput;\s+\}\s+)await confirmationDetails\.onConfirm\(\s+ToolConfirmationOutcome\.ProceedOnce\s+\);"#,
                """
                $1const hookAnswerPayload = confirmationDetails.type === "ask_user_question" && hookResult.updatedInput && typeof hookResult.updatedInput === "object" && "answers" in hookResult.updatedInput ? { answers: hookResult.updatedInput.answers } : void 0;
                $1await confirmationDetails.onConfirm(
                $1  ToolConfirmationOutcome.ProceedOnce,
                $1  hookAnswerPayload
                $1);
                """
            )
        ]

        var patched = source
        var didChange = false
        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.pattern) else {
                continue
            }
            let range = NSRange(patched.startIndex..., in: patched)
            let updated = regex.stringByReplacingMatches(in: patched, range: range, withTemplate: entry.replacement)
            if updated != patched {
                patched = updated
                didChange = true
            }
        }

        return didChange ? patched : nil
    }

    private static func applyCodeBuddyCLIAskUserQuestionCompatibilityPatchIfNeeded() {
        for cliURL in codeBuddyCLIBundleURLs() {
            guard let source = try? String(contentsOf: cliURL, encoding: .utf8),
                  let patched = patchedCodeBuddyCLISourceIfNeeded(source),
                  patched != source else {
                continue
            }

            try? patched.write(to: cliURL, atomically: true, encoding: .utf8)
        }
    }

    private static func codeBuddyCLIBundleURLs() -> [URL] {
        guard let entryPointURL = commandEntryPointURL(named: "codebuddy") else {
            return []
        }

        let packageURL = entryPointURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let distURL = packageURL.appendingPathComponent("dist", isDirectory: true)
        return [
            distURL.appendingPathComponent("codebuddy.js"),
            distURL.appendingPathComponent("codebuddy-headless.js")
        ].filter { FileManager.default.isWritableFile(atPath: $0.path) }
    }

    private static func commandEntryPointURL(named command: String) -> URL? {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", command]
        process.standardOutput = stdout
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            guard let path = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !path.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath()
        } catch {
            return nil
        }
    }

    static func patchedCodeBuddyCLISourceIfNeeded(_ source: String) -> String? {
        let marker = "[PingIsland CodeBuddy CLI AskUserQuestion compatibility]"
        if source.contains(marker) {
            return source
        }

        guard let containerAlias = codeBuddyContainerUtilAlias(in: source) else {
            return nil
        }

        var patched = source
        var didChange = false

        let notificationNeedle = #"try{await this.hookManager.executeHooks(tV.HookEvent.NOTIFICATION,ec)}catch(ei){this.logger.error("Notification hook execution failed:",ei)}"#
        if patched.contains(notificationNeedle) {
            patched = patched.replacingOccurrences(
                of: notificationNeedle,
                with: #"try{return await this.hookManager.executeHooks(tV.HookEvent.NOTIFICATION,ec)}catch(ei){this.logger.error("Notification hook execution failed:",ei)}"#
            )
            didChange = true
        }

        let permissionNeedle = #"let eu=`needs your permission to use ${ea}`;try{await this.sessionHookManager.executeNotificationHooks(ei,eu,tV.NotificationType.PERMISSION_PROMPT)}catch(ei){this.consoleManager.error("Notification hook failed:",ei)}}"#
        if patched.contains(permissionNeedle) {
            let replacement = """
            let eu=`needs your permission to use ${ea}`;try{
            let eI=await this.sessionHookManager.executeNotificationHooks(ei,eu,tV.NotificationType.PERMISSION_PROMPT);
            if("AskUserQuestion"===ea){
            let eR=eI?.hookSpecificOutput?.updatedInput||eI?.hookSpecificOutput?.modifiedInput||eI?.updatedInput||eI?.modifiedInput||eI?.decision?.updatedInput||eI?.hookSpecificOutput?.decision?.updatedInput,eO=eR?.answers;
            if(eO&&"object"==typeof eO){
            let eP=new Map,eD="arguments"in em.rawItem?em.rawItem.arguments:void 0;
            try{let ei="string"==typeof eD?JSON.parse(eD):eD;(Array.isArray(ei?.questions)?ei.questions:[]).forEach((ei,ea)=>{let el="string"==typeof ei?.question?ei.question:"";el&&(eP.set(el,el),"string"==typeof ei?.id&&ei.id&&eP.set(ei.id,el),eP.set(`q_${ea}`,el),eP.set(String(ea),el))})}catch(ei){this.logger.warn?.(`[HandleInterruptions] Failed to parse AskUserQuestion arguments from hook answer: ${ei instanceof Error?ei.message:String(ei)}`)}
            let eN=Object.fromEntries(Object.entries(eO).map(([ei,ea])=>[eP.get(ei)||ei,Array.isArray(ea)?ea.join(", "):ea])),eM=em.rawItem.callId||em.rawItem.id;
            try{\(containerAlias).ContainerUtil.get(el(88056).AskService).doneAsk(eN,eM),this.approve(em),this.logger.info?.(`[PingIsland CodeBuddy CLI AskUserQuestion compatibility] answered id=${eM||"none"}`)}catch(ei){this.logger.warn?.(`[HandleInterruptions] Failed to apply AskUserQuestion hook answer: ${ei instanceof Error?ei.message:String(ei)}`)}
            }}
            }catch(ei){this.consoleManager.error("Notification hook failed:",ei)}}
            """
            patched = patched.replacingOccurrences(of: permissionNeedle, with: replacement)
            didChange = true
        }

        return didChange ? patched : nil
    }

    private static func codeBuddyContainerUtilAlias(in source: String) -> String? {
        guard let permissionRange = source.range(of: #"needs your permission to use"#) else {
            return nil
        }
        let prefix = String(source[..<permissionRange.lowerBound].suffix(200_000))
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|[,\s])([A-Za-z_$][A-Za-z0-9_$]*)=el\(80699\),"#) else {
            return nil
        }
        let range = NSRange(prefix.startIndex..., in: prefix)
        guard let match = regex.matches(in: prefix, range: range).last,
              match.numberOfRanges > 1,
              let aliasRange = Range(match.range(at: 1), in: prefix) else {
            return nil
        }
        return String(prefix[aliasRange])
    }

    private static func normalizedHookEntries(
        _ existingEntries: [[String: Any]]?,
        preferred: [[String: Any]],
        preferredFirst: Bool = false,
        profile: ManagedHookClientProfile? = nil
    ) -> [[String: Any]] {
        let preservedEntries = (existingEntries ?? []).filter { !isIslandManagedHookEntry($0, for: profile) }
        return preferredFirst ? preferred + preservedEntries : preservedEntries + preferred
    }

    private static func removingIslandManagedHooks(
        from hooks: [String: Any],
        profile: ManagedHookClientProfile? = nil
    ) -> [String: Any] {
        var updated = hooks
        for (event, value) in hooks {
            guard var entries = value as? [[String: Any]] else { continue }
            entries.removeAll { isIslandManagedHookEntry($0, for: profile) }
            if entries.isEmpty {
                updated.removeValue(forKey: event)
            } else {
                updated[event] = entries
            }
        }
        return updated
    }

    private static func updateHooks(at url: URL, profile: ManagedHookClientProfile) {
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = HookConfigParser.parseJSONObject(from: data) {
            json = existing
        }

        let activeEvents = effectiveEvents(for: profile)

        if profile.brand == .copilot {
            // GitHub Copilot expects flat command entries and does not include the
            // hook event name in stdin, so we bind the event explicitly here.
            json["version"] = 1
            var hooks = removingIslandManagedHooks(from: json["hooks"] as? [String: Any] ?? [:])
            for event in activeEvents {
                let command = bridgeCommand(
                    source: profile.bridgeSource,
                    extraArguments: profile.bridgeExtraArguments + ["--event", event.name]
                )
                let existingEvent = hooks[event.name] as? [[String: Any]]
                hooks[event.name] = normalizedHookEntries(
                    existingEvent,
                    preferred: makeCopilotHookEntries(command: command, event: event)
                )
            }
            json["hooks"] = hooks
            writeJSONObject(json, to: url)
            return
        }

        let command = bridgeCommand(source: profile.bridgeSource, extraArguments: profile.bridgeExtraArguments)
        let preferredFirst = profile.id == "qoder-cli-hooks"
            || profile.id == "codebuddy-cli-hooks"

        var hooks = removingIslandManagedHooks(from: json["hooks"] as? [String: Any] ?? [:], profile: profile)
        for event in activeEvents {
            let existingEvent = hooks[event.name] as? [[String: Any]]
            hooks[event.name] = normalizedHookEntries(
                existingEvent,
                preferred: makeHookEntries(command: command, event: event),
                preferredFirst: preferredFirst,
                profile: profile
            )
        }

        json["hooks"] = hooks
        if profile.id == "claude-hooks" {
            json["statusLine"] = installedClaudeStatusLineConfiguration(
                preserving: json["statusLine"] as? [String: Any]
            )
        }
        writeJSONObject(json, to: url)
    }

    nonisolated static func installedClaudeStatusLineConfiguration(
        preserving existingStatusLine: [String: Any]?
    ) -> [String: Any] {
        if let existingStatusLine, !isManagedStatusLine(existingStatusLine) {
            return existingStatusLine
        }

        return managedStatusLineConfiguration()
    }

    private static func managedStatusLineConfiguration() -> [String: Any] {
        [
            "type": "command",
            "command": statusLineCommand()
        ]
    }

    private static func statusLineCommand() -> String {
        islandSupportDirectory()
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent(statusLineScriptName)
            .path
    }

    private static func isManagedStatusLine(_ statusLine: [String: Any]?) -> Bool {
        guard let command = statusLine?["command"] as? String else {
            return false
        }

        return command == statusLineCommand()
            || command.contains("/.ping-island/bin/\(statusLineScriptName)")
    }

    private static func writeManagedPlugin(at url: URL, profile: ManagedHookClientProfile) {
        let content = managedPluginSource(for: profile)
        guard !content.isEmpty else { return }

        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        try? Data(content.utf8).write(to: url, options: .atomic)
    }

    private static func removeManagedPlugin(at url: URL, profile: ManagedHookClientProfile) {
        guard containsManagedPlugin(at: url, profile: profile) else {
            return
        }

        try? FileManager.default.removeItem(at: url)
    }

    private static func containsManagedPlugin(at url: URL, profile: ManagedHookClientProfile) -> Bool {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }

        return content.contains(managedMarker(for: profile))
    }

    private static func writeManagedPluginDirectory(at url: URL, profile: ManagedHookClientProfile) {
        let files = managedPluginDirectoryFiles(for: profile)
        guard !files.isEmpty else { return }

        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (name, content) in files {
            let fileURL = url.appendingPathComponent(name)
            try? Data(content.utf8).write(to: fileURL, options: .atomic)
        }
    }

    private static func removeManagedPluginDirectory(at url: URL, profile: ManagedHookClientProfile) {
        guard containsManagedPluginDirectory(at: url, profile: profile) else {
            return
        }

        try? FileManager.default.removeItem(at: url)
    }

    private static func containsManagedPluginDirectory(at url: URL, profile: ManagedHookClientProfile) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            return false
        }

        let marker = managedMarker(for: profile)
        let candidates = [
            url.appendingPathComponent("plugin.yaml"),
            url.appendingPathComponent("__init__.py")
        ]

        return candidates.contains { fileURL in
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
                return false
            }
            return content.contains(marker)
        }
    }

    private static func writeManagedHookDirectory(at url: URL, profile: ManagedHookClientProfile) {
        let files = managedHookDirectoryFiles(for: profile)
        guard !files.isEmpty else { return }

        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (name, content) in files {
            let fileURL = url.appendingPathComponent(name)
            try? Data(content.utf8).write(to: fileURL, options: .atomic)
        }
    }

    private static func removeManagedHookDirectory(at url: URL, profile: ManagedHookClientProfile) {
        guard containsManagedHookDirectory(at: url, profile: profile) else {
            return
        }

        try? FileManager.default.removeItem(at: url)
    }

    private static func containsManagedHookDirectory(at url: URL, profile: ManagedHookClientProfile) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            return false
        }

        let marker = managedMarker(for: profile)
        let candidates = [
            url.appendingPathComponent("HOOK.md"),
            url.appendingPathComponent("handler.ts")
        ]

        return candidates.contains { fileURL in
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
                return false
            }
            return content.contains(marker)
        }
    }

    private static func makeHookEntries(command: String, event: HookInstallEventDescriptor) -> [[String: Any]] {
        var hookCommand: [String: Any] = [
            "type": "command",
            "command": command
        ]
        if let timeout = event.timeout {
            hookCommand["timeout"] = timeout
        }

        return event.templates.map { template in
            switch template {
            case .plain:
                return ["hooks": [hookCommand]]
            case .matcher(let matcher):
                return [
                    "matcher": matcher,
                    "hooks": [hookCommand]
                ]
            case .direct:
                return hookCommand
            }
        }
    }

    private static func makeCopilotHookEntries(command: String, event: HookInstallEventDescriptor) -> [[String: Any]] {
        var entry: [String: Any] = [
            "type": "command",
            "bash": command
        ]
        if let timeout = event.timeout {
            entry["timeoutSec"] = timeout
        }
        return [entry]
    }

    private static func islandSupportDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(supportDirectoryName, isDirectory: true)
    }

    static func bridgeCommandArguments(for profile: ManagedHookClientProfile) -> [String] {
        [
            islandSupportDirectory()
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent(bridgeLauncherName)
                .path,
            "--source",
            profile.bridgeSource
        ] + profile.bridgeExtraArguments
    }

    private static func bridgeCommand(source: String, extraArguments: [String] = []) -> String {
        let launcherPath = islandSupportDirectory()
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent(bridgeLauncherName)
            .path
        return ([launcherPath, "--source", source] + extraArguments)
            .map(shellQuotedIfNeeded)
            .joined(separator: " ")
    }

    private static func containsManagedHooks(at url: URL, profile: ManagedHookClientProfile? = nil) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let json = HookConfigParser.parseJSONObject(from: data),
              let hooks = json["hooks"] as? [String: Any] else {
            return false
        }

        for (_, value) in hooks {
            if let entries = value as? [[String: Any]] {
                for entry in entries {
                    if isIslandManagedHookEntry(entry, for: profile) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isIslandManagedHookEntry(
        _ entry: [String: Any],
        for profile: ManagedHookClientProfile? = nil
    ) -> Bool {
        if let command = hookCommandString(from: entry) {
            return isIslandManagedHookCommand(command, for: profile)
        }

        if let nestedHooks = entry["hooks"] as? [[String: Any]] {
            return nestedHooks.contains { hook in
                guard let command = hookCommandString(from: hook) else { return false }
                return isIslandManagedHookCommand(command, for: profile)
            }
        }

        return false
    }

    private static func hookCommandString(from entry: [String: Any]) -> String? {
        let candidates = [
            entry["command"] as? String,
            entry["bash"] as? String,
            entry["powershell"] as? String
        ]
        return candidates.compactMap { command in
            let trimmed = command?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }.first
    }

    private static func isIslandManagedHookCommand(
        _ command: String,
        for profile: ManagedHookClientProfile? = nil
    ) -> Bool {
        let normalized = command.lowercased()
        let isManaged = normalized.contains("/.ping-island/bin/ping-island-bridge")
            || normalized.contains("/.ping-island/bin/island-bridge")
        guard isManaged, let profile else {
            return isManaged
        }

        switch profile.id {
        case "codebuddy-hooks":
            return hookCommand(command, hasClientKind: "codebuddy")
        case "codebuddy-cli-hooks":
            return hookCommand(command, hasClientKind: "codebuddy-cli")
        case "workbuddy-hooks":
            return hookCommand(command, hasClientKind: "workbuddy")
        case "qoder-hooks":
            return hookCommand(command, hasClientKind: "qoder")
        case "qoder-cli-hooks":
            return hookCommand(command, hasClientKind: "qoder-cli")
        case "qoderwork-hooks":
            return hookCommand(command, hasClientKind: "qoderwork")
        default:
            return true
        }
    }

    private static func hookCommand(_ command: String, hasClientKind clientKind: String) -> Bool {
        let escapedKind = NSRegularExpression.escapedPattern(for: clientKind)
        let pattern = #"(^|\s)--client-kind\s+(?:'\#(escapedKind)'|"\#(escapedKind)"|\#(escapedKind))(?=\s|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(command.startIndex..., in: command)
        return regex.firstMatch(in: command, range: range) != nil
    }

    static func managedMarker(for profile: ManagedHookClientProfile) -> String {
        "Ping Island managed integration: \(profile.id)"
    }

    static func customInstallations() -> [CustomHookInstallation] {
        guard let data = UserDefaults.standard.data(forKey: customInstallationsDefaultsKey),
              let installations = try? JSONDecoder().decode([CustomHookInstallation].self, from: data) else {
            return []
        }
        return installations
    }

    static func installCustom(profileID: String, directoryPath: String) {
        guard let profile = ClientProfileRegistry.managedHookProfile(id: profileID) else {
            return
        }

        let directoryURL = URL(fileURLWithPath: directoryPath)
        let url = customInstallationURL(for: profile, baseDirectory: directoryURL)
        let activationConfigURL = customActivationConfigurationURL(for: profile, baseDirectory: directoryURL)

        installBridgeLauncherIfNeeded()
        switch profile.installationKind {
        case .jsonHooks:
            updateHooks(at: url, profile: profile)
        case .pluginFile:
            writeManagedPlugin(at: url, profile: profile)
            setManagedPluginEnabled(true, for: profile, customConfigURL: activationConfigURL, pluginURL: url)
        case .pluginDirectory:
            writeManagedPluginDirectory(at: url, profile: profile)
        case .hookDirectory:
            writeManagedHookDirectory(at: url, profile: profile)
            setInternalHookEnabled(true, for: profile, customConfigURL: activationConfigURL)
        case .tomlHooks:
            updateTOMLHooks(at: url, profile: profile)
        }

        let installation = CustomHookInstallation(
            id: UUID().uuidString,
            profileID: profileID,
            customPath: url.path,
            installedAt: Date()
        )
        var existing = customInstallations()
        existing.append(installation)
        persistCustomInstallations(existing)
    }

    static func uninstallCustom(id: String) {
        var installations = customInstallations()
        guard let index = installations.firstIndex(where: { $0.id == id }) else {
            return
        }

        let installation = installations[index]
        let url = installation.customURL

        if let profile = ClientProfileRegistry.managedHookProfile(id: installation.profileID) {
            let activationConfigURL = customActivationConfigurationURL(for: profile, installedURL: url)
            switch profile.installationKind {
            case .jsonHooks:
                removeManagedHooks(at: url)
            case .pluginFile:
                removeManagedPlugin(at: url, profile: profile)
                setManagedPluginEnabled(false, for: profile, customConfigURL: activationConfigURL, pluginURL: url)
            case .pluginDirectory:
                removeManagedPluginDirectory(at: url, profile: profile)
            case .hookDirectory:
                removeManagedHookDirectory(at: url, profile: profile)
                setInternalHookEnabled(false, for: profile, customConfigURL: activationConfigURL)
            case .tomlHooks:
                removeManagedTOMLHooks(at: url)
            }
        }

        installations.remove(at: index)
        persistCustomInstallations(installations)
    }

    static func isCustomInstalled(_ installation: CustomHookInstallation) -> Bool {
        guard let profile = ClientProfileRegistry.managedHookProfile(id: installation.profileID) else {
            return false
        }
        let url = installation.customURL
        switch profile.installationKind {
        case .jsonHooks:
            return containsManagedHooks(at: url)
        case .pluginFile:
            return containsManagedPlugin(at: url, profile: profile)
        case .pluginDirectory:
            return containsManagedPluginDirectory(at: url, profile: profile)
        case .hookDirectory:
            let activationConfigURL = customActivationConfigurationURL(for: profile, installedURL: url)
            return containsManagedHookDirectory(at: url, profile: profile)
                && isInternalHookEnabled(at: activationConfigURL, for: profile)
        case .tomlHooks:
            return containsManagedTOMLHooks(at: url)
        }
    }

    private static func persistCustomInstallations(_ installations: [CustomHookInstallation]) {
        guard let data = try? JSONEncoder().encode(installations) else {
            return
        }
        UserDefaults.standard.set(data, forKey: customInstallationsDefaultsKey)
    }

    // MARK: - JSON Utilities

    nonisolated static func remoteBridgeBinaryURL() -> URL? {
        preferredBridgeBinaryURL()
    }

    nonisolated static func managedBridgeCommand(
        source: String,
        extraArguments: [String],
        launcherPath: String,
        socketPath: String?
    ) -> String {
        var components: [String] = []
        if let socketPath, !socketPath.isEmpty {
            components.append("ISLAND_SOCKET_PATH=\(shellQuoted(socketPath))")
        }
        components.append(shellQuoted(launcherPath))
        components.append("--source")
        components.append(source)
        components.append(contentsOf: extraArguments.map(shellQuoted))
        return components.joined(separator: " ")
    }

    nonisolated static func updatedInternalHookConfigurationData(
        existingData: Data?,
        entryName: String,
        installing: Bool
    ) -> Data {
        var json: [String: Any] = [:]
        if let existingData,
           let existing = HookConfigParser.parseJSONObject(from: existingData) {
            json = existing
        }

        var hooks = json["hooks"] as? [String: Any] ?? [:]
        var internalHooks = hooks["internal"] as? [String: Any] ?? [:]
        var entries = internalHooks["entries"] as? [String: Any] ?? [:]
        var entry = entries[entryName] as? [String: Any] ?? [:]

        entry["enabled"] = installing
        entries[entryName] = entry

        if installing {
            internalHooks["enabled"] = true
        }

        internalHooks["entries"] = entries
        hooks["internal"] = internalHooks
        json["hooks"] = hooks

        return (try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        )) ?? Data("{}".utf8)
    }

    nonisolated static func isInternalHookEnabled(
        existingData: Data?,
        entryName: String
    ) -> Bool {
        guard let existingData,
              let json = HookConfigParser.parseJSONObject(from: existingData),
              let hooks = json["hooks"] as? [String: Any],
              let internalHooks = hooks["internal"] as? [String: Any],
              let entries = internalHooks["entries"] as? [String: Any],
              let entry = entries[entryName] as? [String: Any],
              let enabled = entry["enabled"] as? Bool else {
            return false
        }

        return enabled
    }

    nonisolated static func updatedConfigurationData(
        existingData: Data?,
        profile: ManagedHookClientProfile,
        customCommand: String,
        installing: Bool,
        removingCommandPrefixes: [String] = [],
        pluginURL: URL? = nil
    ) -> Data {
        var json: [String: Any] = [:]
        if let existingData,
           let existing = HookConfigParser.parseJSONObject(from: existingData) {
            json = existing
        }

        switch profile.installationKind {
        case .jsonHooks:
            var hooks = json["hooks"] as? [String: Any] ?? [:]
            if installing {
                hooks = removingIslandManagedHooks(from: hooks, profile: profile)
                let preferredFirst = profile.id == "qoder-cli-hooks"
                    || profile.id == "codebuddy-cli-hooks"
                for event in profile.events {
                    let existingEvent = sanitizedHookEntries(
                        hooks[event.name] as? [[String: Any]],
                        removingCommandPrefixes: removingCommandPrefixes
                    )
                    hooks[event.name] = normalizedHookEntries(
                        existingEvent,
                        preferred: makeHookEntries(command: customCommand, event: event),
                        preferredFirst: preferredFirst,
                        profile: profile
                    )
                }
            } else {
                for (event, value) in hooks {
                    guard var entries = value as? [[String: Any]] else { continue }
                    entries.removeAll { entry in
                        isIslandManagedHookEntry(entry, for: profile)
                    }
                    if entries.isEmpty {
                        hooks.removeValue(forKey: event)
                    } else {
                        hooks[event] = entries
                    }
                }
            }

            if hooks.isEmpty {
                json.removeValue(forKey: "hooks")
            } else {
                json["hooks"] = hooks
            }

        case .pluginFile:
            let targetPluginURL = pluginURL ?? profile.primaryConfigurationURL
            let pluginSpecifier = targetPluginURL.absoluteURL.absoluteString
            let pluginPath = targetPluginURL.path
            let existingPlugins = json["plugin"] as? [Any] ?? []
            let filteredPlugins = existingPlugins.filter { entry in
                !pluginEntry(entry, matches: pluginSpecifier, pluginPath: pluginPath)
            }

            if installing {
                json["plugin"] = filteredPlugins + [pluginSpecifier]
            } else if filteredPlugins.isEmpty {
                json.removeValue(forKey: "plugin")
            } else {
                json["plugin"] = filteredPlugins
            }
        case .pluginDirectory, .hookDirectory:
            break
        case .tomlHooks:
            break
        }

        let data = (try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        )) ?? Data("{}".utf8)
        return data
    }

    private static func sanitizedHookEntries(
        _ entries: [[String: Any]]?,
        removingCommandPrefixes: [String]
    ) -> [[String: Any]]? {
        guard !removingCommandPrefixes.isEmpty else { return entries }
        return entries?.filter { entry in
            !entryContainsCommand(entry, withPrefixes: removingCommandPrefixes)
        }
    }

    private static func entryContainsCommand(
        _ entry: [String: Any],
        withPrefixes prefixes: [String]
    ) -> Bool {
        if let command = hookCommandString(from: entry) {
            return prefixes.contains { command.hasPrefix($0) }
        }

        if let nestedHooks = entry["hooks"] as? [[String: Any]] {
            return nestedHooks.contains { hook in
                guard let command = hookCommandString(from: hook) else { return false }
                return prefixes.contains { command.hasPrefix($0) }
            }
        }

        return false
    }

    private static func writeJSONObject(_ json: [String: Any], to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if let data = try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: url)
        }
    }

    private static func writeData(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    private static func customInstallationURL(for profile: ManagedHookClientProfile, baseDirectory: URL) -> URL {
        switch profile.installationKind {
        case .jsonHooks, .pluginFile:
            return baseDirectory.appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent)
        case .tomlHooks:
            return baseDirectory.appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent)
        case .pluginDirectory:
            if baseDirectory.lastPathComponent == ".hermes" {
                return baseDirectory
                    .appendingPathComponent("plugins", isDirectory: true)
                    .appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent, isDirectory: true)
            }
            if baseDirectory.lastPathComponent == "plugins" {
                return baseDirectory.appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent, isDirectory: true)
            }
            return baseDirectory.appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent, isDirectory: true)
        case .hookDirectory:
            let selectedName = baseDirectory.lastPathComponent
            if selectedName == ".openclaw" || FileManager.default.fileExists(atPath: baseDirectory.appendingPathComponent("openclaw.json").path) {
                return baseDirectory
                    .appendingPathComponent("hooks", isDirectory: true)
                    .appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent, isDirectory: true)
            }
            if selectedName == "hooks" {
                return baseDirectory.appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent, isDirectory: true)
            }
            return baseDirectory.appendingPathComponent(profile.primaryConfigurationURL.lastPathComponent, isDirectory: true)
        }
    }

    private static func customActivationConfigurationURL(for profile: ManagedHookClientProfile, baseDirectory: URL) -> URL? {
        switch profile.installationKind {
        case .pluginFile:
            if baseDirectory.lastPathComponent == "plugins" {
                return baseDirectory.deletingLastPathComponent().appendingPathComponent("opencode.json")
            }
            return baseDirectory.appendingPathComponent("opencode.json")
        case .jsonHooks, .pluginDirectory, .tomlHooks:
            return nil
        case .hookDirectory:
            break
        }

        let selectedName = baseDirectory.lastPathComponent
        if selectedName == ".openclaw" || FileManager.default.fileExists(atPath: baseDirectory.appendingPathComponent("openclaw.json").path) {
            return baseDirectory.appendingPathComponent("openclaw.json")
        }
        if selectedName == "hooks" {
            return baseDirectory.deletingLastPathComponent().appendingPathComponent("openclaw.json")
        }
        return profile.activationConfigurationURL
    }

    private static func customActivationConfigurationURL(for profile: ManagedHookClientProfile, installedURL: URL) -> URL? {
        switch profile.installationKind {
        case .pluginFile:
            return installedURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("opencode.json")
        case .jsonHooks, .pluginDirectory, .tomlHooks:
            return nil
        case .hookDirectory:
            break
        }
        let parent = installedURL.deletingLastPathComponent()
        if parent.lastPathComponent == "hooks" {
            return parent.deletingLastPathComponent().appendingPathComponent("openclaw.json")
        }
        return profile.activationConfigurationURL
    }

    private static func isInternalHookEnabled(at url: URL?, for profile: ManagedHookClientProfile) -> Bool {
        guard let url,
              let entryName = profile.activationEntryName,
              let data = try? Data(contentsOf: url) else {
            return false
        }
        return isInternalHookEnabled(existingData: data, entryName: entryName)
    }

    private nonisolated static func shellQuoted(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private nonisolated static func shellQuotedIfNeeded(_ string: String) -> String {
        let safeCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_+-=.,/:@%")
        if string.rangeOfCharacter(from: safeCharacters.inverted) == nil {
            return string
        }
        return shellQuoted(string)
    }

    nonisolated static func isManagedPluginEnabled(existingData: Data?, pluginURL: URL) -> Bool {
        guard let existingData,
              let json = HookConfigParser.parseJSONObject(from: existingData),
              let plugins = json["plugin"] as? [Any] else {
            return false
        }

        let pluginSpecifier = pluginURL.absoluteURL.absoluteString
        let pluginPath = pluginURL.path
        return plugins.contains { pluginEntry($0, matches: pluginSpecifier, pluginPath: pluginPath) }
    }

    private static func pluginEntry(_ entry: Any, matches pluginSpecifier: String, pluginPath: String) -> Bool {
        if let string = entry as? String {
            return normalizedPluginLocation(string) == normalizedPluginLocation(pluginSpecifier)
                || normalizedPluginLocation(string) == normalizedPluginLocation(pluginPath)
        }

        if let pair = entry as? [Any],
           let string = pair.first as? String {
            return normalizedPluginLocation(string) == normalizedPluginLocation(pluginSpecifier)
                || normalizedPluginLocation(string) == normalizedPluginLocation(pluginPath)
        }

        return false
    }

    private static func normalizedPluginLocation(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.isFileURL {
            return url.standardizedFileURL.path
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }
}
