import Darwin
import Foundation

enum UserHomeDirectoryResolver {
    nonisolated static var hookConfigurationHomeDirectory: URL {
#if APP_STORE
        if let passwd = getpwuid(getuid()),
           let home = passwd.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home), isDirectory: true)
        }
#endif
        return FileManager.default.homeDirectoryForCurrentUser
    }
}

enum HookProtocolFamily: String, Sendable {
    case claudeHooks
    case codexHooks
    case codexAppServer
    case geminiHooks
}

enum SessionClientBrand: String, Codable, Equatable, Sendable {
    case claude
    case codebuddy
    case codex
    case gemini
    case hermes
    case qwen
    case opencode
    case qoder
    case copilot
    case neutral
    case kimi
}

enum SessionAssistantLabelMode: String, Sendable {
    case providerDisplayName
    case badgeLabel
}

enum HookInstallEntryTemplate: Sendable {
    case plain
    case matcher(String)
    /// Writes a flat {"command": "...", "type": "command"} entry without the
    /// Claude Code-style {"hooks": [...]} wrapper. Required for Cursor which
    /// does not support the nested hooks format.
    case direct
}

enum ManagedHookInstallationKind: Sendable, Equatable {
    case jsonHooks
    case pluginFile
    case pluginDirectory
    case hookDirectory
    case tomlHooks
}

struct HookInstallEventDescriptor: Sendable {
    let name: String
    let templates: [HookInstallEntryTemplate]
    let timeout: Int?

    init(name: String, templates: [HookInstallEntryTemplate], timeout: Int? = nil) {
        self.name = name
        self.templates = templates
        self.timeout = timeout
    }

    nonisolated var category: HookInstallEventCategory {
        HookInstallEventCategory.category(forEventName: name)
    }
}

enum HookInstallEventCategory: String, CaseIterable, Sendable, Identifiable {
    case approvals
    case notifications
    case lifecycle
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .approvals: return "审批"
        case .notifications: return "通知"
        case .lifecycle: return "生命周期"
        case .activity: return "活动追踪"
        }
    }

    var subtitle: String {
        switch self {
        case .approvals: return "工具调用审批与权限请求，可能需要用户回应"
        case .notifications: return "用户提示与通知事件"
        case .lifecycle: return "会话开始/结束与子任务事件"
        case .activity: return "工具完成、压缩等后台事件"
        }
    }

    var iconSymbolName: String {
        switch self {
        case .approvals: return "checkmark.shield.fill"
        case .notifications: return "bell.fill"
        case .lifecycle: return "circle.lefthalf.filled"
        case .activity: return "waveform.path"
        }
    }

    static func category(forEventName name: String) -> HookInstallEventCategory {
        switch name {
        case "PreToolUse", "PermissionRequest":
            return .approvals
        case "Notification", "UserPromptSubmit", "userPromptSubmitted":
            return .notifications
        case "SessionStart", "SessionEnd", "Stop", "SubagentStart", "SubagentStop",
             "BeforeAgent", "AfterAgent",
             "sessionStart", "sessionEnd", "agentStop", "subagentStop",
             "command:new", "command:reset", "command:stop":
            return .lifecycle
        case "PostToolUse", "PostToolUseFailure", "PreCompact", "PreCompress",
             "BeforeTool", "AfterTool",
             "preToolUse", "postToolUse", "errorOccurred",
             "message:received", "message:sent",
             "session:compact:before", "session:compact:after", "session:patch":
            return .activity
        default:
            return .activity
        }
    }
}

struct HookInstallSelection: Sendable, Equatable {
    var enabledEventNames: Set<String>

    static func defaultSelection(for profile: ManagedHookClientProfile) -> HookInstallSelection {
        HookInstallSelection(enabledEventNames: Set(profile.events.map(\.name)))
    }

    func filteredEvents(for profile: ManagedHookClientProfile) -> [HookInstallEventDescriptor] {
        profile.events.filter { enabledEventNames.contains($0.name) }
    }

    var isEmpty: Bool { enabledEventNames.isEmpty }
}

struct ManagedHookClientProfile: Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let installationKind: ManagedHookInstallationKind
    let alwaysVisibleInSettings: Bool
    let logoAssetName: String?
    let prefersBundledLogoOverAppIcon: Bool
    let localAppBundleIdentifiers: [String]
    let iconSymbolName: String
    let configurationRelativePaths: [String]
    let activationConfigurationRelativePath: String?
    let activationEntryName: String?
    let bridgeSource: String
    let bridgeExtraArguments: [String]
    let defaultEnabled: Bool
    let brand: SessionClientBrand
    let events: [HookInstallEventDescriptor]

    init(
        id: String,
        title: String,
        subtitle: String,
        installationKind: ManagedHookInstallationKind = .jsonHooks,
        alwaysVisibleInSettings: Bool = false,
        logoAssetName: String? = nil,
        prefersBundledLogoOverAppIcon: Bool = false,
        localAppBundleIdentifiers: [String] = [],
        iconSymbolName: String,
        configurationRelativePath: String,
        activationConfigurationRelativePath: String? = nil,
        activationEntryName: String? = nil,
        bridgeSource: String,
        bridgeExtraArguments: [String],
        defaultEnabled: Bool,
        brand: SessionClientBrand,
        events: [HookInstallEventDescriptor]
    ) {
        self.init(
            id: id,
            title: title,
            subtitle: subtitle,
            installationKind: installationKind,
            alwaysVisibleInSettings: alwaysVisibleInSettings,
            logoAssetName: logoAssetName,
            prefersBundledLogoOverAppIcon: prefersBundledLogoOverAppIcon,
            localAppBundleIdentifiers: localAppBundleIdentifiers,
            iconSymbolName: iconSymbolName,
            configurationRelativePaths: [configurationRelativePath],
            activationConfigurationRelativePath: activationConfigurationRelativePath,
            activationEntryName: activationEntryName,
            bridgeSource: bridgeSource,
            bridgeExtraArguments: bridgeExtraArguments,
            defaultEnabled: defaultEnabled,
            brand: brand,
            events: events
        )
    }

    init(
        id: String,
        title: String,
        subtitle: String,
        installationKind: ManagedHookInstallationKind = .jsonHooks,
        alwaysVisibleInSettings: Bool = false,
        logoAssetName: String? = nil,
        prefersBundledLogoOverAppIcon: Bool = false,
        localAppBundleIdentifiers: [String] = [],
        iconSymbolName: String,
        configurationRelativePaths: [String],
        activationConfigurationRelativePath: String? = nil,
        activationEntryName: String? = nil,
        bridgeSource: String,
        bridgeExtraArguments: [String],
        defaultEnabled: Bool,
        brand: SessionClientBrand,
        events: [HookInstallEventDescriptor]
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.installationKind = installationKind
        self.alwaysVisibleInSettings = alwaysVisibleInSettings
        self.logoAssetName = logoAssetName
        self.prefersBundledLogoOverAppIcon = prefersBundledLogoOverAppIcon
        self.localAppBundleIdentifiers = localAppBundleIdentifiers
        self.iconSymbolName = iconSymbolName
        self.configurationRelativePaths = configurationRelativePaths
        self.activationConfigurationRelativePath = activationConfigurationRelativePath
        self.activationEntryName = activationEntryName
        self.bridgeSource = bridgeSource
        self.bridgeExtraArguments = bridgeExtraArguments
        self.defaultEnabled = defaultEnabled
        self.brand = brand
        self.events = events
    }

    nonisolated var configurationURLs: [URL] {
        configurationURLs(homeDirectory: UserHomeDirectoryResolver.hookConfigurationHomeDirectory)
    }

    nonisolated var primaryConfigurationURL: URL {
        configurationURLs[0]
    }

    nonisolated var activationConfigurationURL: URL? {
        guard let activationConfigurationRelativePath else {
            return nil
        }
        return Self.resolveConfigurationURL(relativePath: activationConfigurationRelativePath)
    }

    nonisolated func configurationURLs(homeDirectory: URL) -> [URL] {
        configurationRelativePaths.map {
            Self.resolveConfigurationURL(relativePath: $0, homeDirectory: homeDirectory)
        }
    }

    nonisolated func primaryConfigurationURL(homeDirectory: URL) -> URL {
        configurationURLs(homeDirectory: homeDirectory)[0]
    }

    nonisolated func activationConfigurationURL(homeDirectory: URL) -> URL? {
        guard let activationConfigurationRelativePath else {
            return nil
        }
        return Self.resolveConfigurationURL(
            relativePath: activationConfigurationRelativePath,
            homeDirectory: homeDirectory
        )
    }

    nonisolated var supportsEventSelection: Bool {
        installationKind == .jsonHooks && !events.isEmpty
    }

    nonisolated var availableEventCategories: [HookInstallEventCategory] {
        let present = Set(events.map(\.category))
        return HookInstallEventCategory.allCases.filter { present.contains($0) }
    }

    nonisolated func events(in category: HookInstallEventCategory) -> [HookInstallEventDescriptor] {
        events.filter { $0.category == category }
    }

    nonisolated var reinstallDescriptionFormat: String {
        switch installationKind {
        case .jsonHooks:
            return "这会重新写入 %@ 的 Island hooks 配置，并保留其他非 Island hooks。"
        case .pluginFile:
            return "这会重新生成 %@ 的 Island 插件文件，并覆盖旧的 Island 托管版本。"
        case .pluginDirectory:
            return "这会重新生成 %@ 的 Island 插件目录，并覆盖旧的 Island 托管版本。"
        case .hookDirectory:
            return "这会重新生成 %@ 的 Island hook 目录，并刷新 OpenClaw 的启用状态。"
        case .tomlHooks:
            return "这会重新写入 %@ 的 Island hooks TOML 配置，并保留其他非 Island 设置。"
        }
    }

    nonisolated private static func resolveConfigurationURL(relativePath: String) -> URL {
        resolveConfigurationURL(
            relativePath: relativePath,
            homeDirectory: UserHomeDirectoryResolver.hookConfigurationHomeDirectory
        )
    }

    nonisolated private static func resolveConfigurationURL(
        relativePath: String,
        homeDirectory: URL
    ) -> URL {
        return relativePath
            .split(separator: "/")
            .reduce(homeDirectory) { partialURL, component in
                partialURL.appendingPathComponent(String(component))
            }
    }
}

struct SessionClientProfile: Identifiable, Sendable {
    let id: String
    let provider: SessionProvider
    let family: HookProtocolFamily
    let kind: SessionClientKind
    let displayName: String
    let assistantLabelMode: SessionAssistantLabelMode
    let brand: SessionClientBrand
    let defaultBundleIdentifier: String?
    let defaultOrigin: String?
    let recognizedKinds: Set<String>
    let exactAliases: Set<String>
    let keywordAliases: Set<String>
    let bundleIdentifiers: Set<String>

    nonisolated func matchScore(
        explicitKind: String?,
        explicitName: String?,
        explicitBundleIdentifier: String?,
        terminalBundleIdentifier: String?,
        origin: String?,
        originator: String?,
        threadSource: String?,
        processName: String?
    ) -> Int {
        var score = 0

        if let normalizedKind = Self.normalize(explicitKind), recognizedKinds.contains(normalizedKind) {
            score += 100
        }

        let bundleCandidates = [explicitBundleIdentifier, terminalBundleIdentifier]
            .compactMap(Self.normalize)
        if bundleCandidates.contains(where: bundleIdentifiers.contains) {
            score += 90
        }

        let exactCandidates = [explicitName, originator, processName, origin, threadSource]
            .compactMap(Self.normalize)
        if exactCandidates.contains(where: exactAliases.contains) {
            score += 60
        }

        if exactCandidates.contains(where: containsKeywordAlias(_:)) {
            score += 20
        }

        return score
    }

    nonisolated func matchesLabelAlias(_ rawValue: String) -> Bool {
        guard let normalized = Self.normalize(rawValue) else {
            return false
        }
        return exactAliases.contains(normalized)
            || recognizedKinds.contains(normalized)
            || containsKeywordAlias(normalized)
    }

    nonisolated func labelAliasScore(_ rawValue: String) -> Int {
        guard let normalized = Self.normalize(rawValue) else {
            return 0
        }
        if exactAliases.contains(normalized) || recognizedKinds.contains(normalized) {
            return 2
        }
        if containsKeywordAlias(normalized) {
            return 1
        }
        return 0
    }

    nonisolated private func containsKeywordAlias(_ normalizedValue: String) -> Bool {
        keywordAliases.contains { normalizedValue.contains($0) }
    }

    nonisolated private static func normalize(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}

struct ManagedIDEExtensionProfile: Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let showsInSettings: Bool
    let alwaysVisibleInSettings: Bool
    let logoAssetName: String?
    let prefersBundledLogoOverAppIcon: Bool
    let sessionFocusStrategy: IDESessionFocusStrategy?
    let localAppBundleIdentifiers: [String]
    let iconSymbolName: String
    let extensionRootRelativePaths: [String]
    let extensionRegistryRelativePaths: [String]
    let uriScheme: String
    let exactBundleIdentifiers: Set<String>
    let bundleIdentifierKeywords: Set<String>
    let appNameKeywords: Set<String>

    init(
        id: String,
        title: String,
        subtitle: String,
        showsInSettings: Bool = true,
        alwaysVisibleInSettings: Bool = false,
        logoAssetName: String? = nil,
        prefersBundledLogoOverAppIcon: Bool = false,
        sessionFocusStrategy: IDESessionFocusStrategy? = nil,
        localAppBundleIdentifiers: [String] = [],
        iconSymbolName: String,
        extensionRootRelativePath: String,
        extensionRegistryRelativePath: String? = nil,
        uriScheme: String,
        exactBundleIdentifiers: Set<String> = [],
        bundleIdentifierKeywords: Set<String> = [],
        appNameKeywords: Set<String> = []
    ) {
        self.init(
            id: id,
            title: title,
            subtitle: subtitle,
            showsInSettings: showsInSettings,
            alwaysVisibleInSettings: alwaysVisibleInSettings,
            logoAssetName: logoAssetName,
            prefersBundledLogoOverAppIcon: prefersBundledLogoOverAppIcon,
            sessionFocusStrategy: sessionFocusStrategy,
            localAppBundleIdentifiers: localAppBundleIdentifiers,
            iconSymbolName: iconSymbolName,
            extensionRootRelativePaths: [extensionRootRelativePath],
            extensionRegistryRelativePaths: extensionRegistryRelativePath.map { [$0] } ?? [],
            uriScheme: uriScheme,
            exactBundleIdentifiers: exactBundleIdentifiers,
            bundleIdentifierKeywords: bundleIdentifierKeywords,
            appNameKeywords: appNameKeywords
        )
    }

    init(
        id: String,
        title: String,
        subtitle: String,
        showsInSettings: Bool = true,
        alwaysVisibleInSettings: Bool = false,
        logoAssetName: String? = nil,
        prefersBundledLogoOverAppIcon: Bool = false,
        sessionFocusStrategy: IDESessionFocusStrategy? = nil,
        localAppBundleIdentifiers: [String] = [],
        iconSymbolName: String,
        extensionRootRelativePaths: [String],
        extensionRegistryRelativePaths: [String] = [],
        uriScheme: String,
        exactBundleIdentifiers: Set<String> = [],
        bundleIdentifierKeywords: Set<String> = [],
        appNameKeywords: Set<String> = []
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.showsInSettings = showsInSettings
        self.alwaysVisibleInSettings = alwaysVisibleInSettings
        self.logoAssetName = logoAssetName
        self.prefersBundledLogoOverAppIcon = prefersBundledLogoOverAppIcon
        self.sessionFocusStrategy = sessionFocusStrategy
        self.localAppBundleIdentifiers = localAppBundleIdentifiers
        self.iconSymbolName = iconSymbolName
        self.extensionRootRelativePaths = extensionRootRelativePaths
        self.extensionRegistryRelativePaths = extensionRegistryRelativePaths
        self.uriScheme = uriScheme
        self.exactBundleIdentifiers = Set(exactBundleIdentifiers.map { $0.lowercased() })
        self.bundleIdentifierKeywords = Set(bundleIdentifierKeywords.map { $0.lowercased() })
        self.appNameKeywords = Set(appNameKeywords.map { $0.lowercased() })
    }

    nonisolated var supportsSessionFocus: Bool {
        sessionFocusStrategy != nil
    }

    nonisolated var prefersWorkspaceWindowRouting: Bool {
        switch uriScheme {
        case "vscode", "cursor", "trae", "codebuddy", "qoder", "qoder-work":
            return true
        default:
            return false
        }
    }

    nonisolated var prefersWorkspaceURLRouting: Bool {
        uriScheme == "qoder" || uriScheme == "qoder-work"
    }

    nonisolated var extensionRootURLs: [URL] {
        extensionRootRelativePaths.map(Self.resolveRootURL(relativePath:))
    }

    nonisolated var primaryExtensionRootURL: URL {
        extensionRootURLs[0]
    }

    nonisolated var extensionRegistryURLs: [URL] {
        extensionRegistryRelativePaths.map(Self.resolveRootURL(relativePath:))
    }

    nonisolated private static func resolveRootURL(relativePath: String) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return relativePath
            .split(separator: "/")
            .reduce(home) { partialURL, component in
                partialURL.appendingPathComponent(String(component))
            }
    }
}

enum IDESessionFocusStrategy: String, Sendable {
    case qoderChatHistory
}

// ClientProfileRegistry extracted to ClientProfileRegistry.swift
