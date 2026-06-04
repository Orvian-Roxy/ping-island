import Foundation

/// Custom hook installation management.
enum HookCustomInstallation {
    private static let customInstallationsDefaultsKey = "HookInstaller.customInstallations.v1"

    static func customInstallations() -> [HookInstaller.CustomHookInstallation] {
        guard let data = UserDefaults.standard.data(forKey: customInstallationsDefaultsKey),
              let installations = try? JSONDecoder().decode([HookInstaller.CustomHookInstallation].self, from: data) else {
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

        HookInstaller.installBridgeLauncherIfNeeded()
        switch profile.installationKind {
        case .jsonHooks:
            HookInstaller.updateHooks(at: url, profile: profile)
        case .pluginFile:
            HookInstaller.writeManagedPlugin(at: url, profile: profile)
            HookInstaller.setManagedPluginEnabled(true, for: profile, customConfigURL: activationConfigURL, pluginURL: url)
        case .pluginDirectory:
            HookInstaller.writeManagedPluginDirectory(at: url, profile: profile)
        case .hookDirectory:
            HookInstaller.writeManagedHookDirectory(at: url, profile: profile)
            HookInstaller.setInternalHookEnabled(true, for: profile, customConfigURL: activationConfigURL)
        case .tomlHooks:
            HookInstaller.updateTOMLHooks(at: url, profile: profile)
        }

        let installation = HookInstaller.CustomHookInstallation(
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
                HookInstaller.removeManagedHooks(at: url)
            case .pluginFile:
                HookInstaller.removeManagedPlugin(at: url, profile: profile)
                HookInstaller.setManagedPluginEnabled(false, for: profile, customConfigURL: activationConfigURL, pluginURL: url)
            case .pluginDirectory:
                HookInstaller.removeManagedPluginDirectory(at: url, profile: profile)
            case .hookDirectory:
                HookInstaller.removeManagedHookDirectory(at: url, profile: profile)
                HookInstaller.setInternalHookEnabled(false, for: profile, customConfigURL: activationConfigURL)
            case .tomlHooks:
                HookInstaller.removeManagedTOMLHooks(at: url)
            }
        }

        installations.remove(at: index)
        persistCustomInstallations(installations)
    }

    static func isCustomInstalled(_ installation: HookInstaller.CustomHookInstallation) -> Bool {
        guard let profile = ClientProfileRegistry.managedHookProfile(id: installation.profileID) else {
            return false
        }
        let url = installation.customURL
        switch profile.installationKind {
        case .jsonHooks:
            return HookInstaller.containsManagedHooks(at: url)
        case .pluginFile:
            return HookInstaller.containsManagedPlugin(at: url, profile: profile)
        case .pluginDirectory:
            return HookInstaller.containsManagedPluginDirectory(at: url, profile: profile)
        case .hookDirectory:
            let activationConfigURL = customActivationConfigurationURL(for: profile, installedURL: url)
            return HookInstaller.containsManagedHookDirectory(at: url, profile: profile)
                && HookInstaller.isInternalHookEnabled(at: activationConfigURL, for: profile)
        case .tomlHooks:
            return HookInstaller.containsManagedTOMLHooks(at: url)
        }
    }

    private static func persistCustomInstallations(_ installations: [HookInstaller.CustomHookInstallation]) {
        guard let data = try? JSONEncoder().encode(installations) else {
            return
        }
        UserDefaults.standard.set(data, forKey: customInstallationsDefaultsKey)
    }

    private static func customInstallationURL(for profile: ManagedHookClientProfile, baseDirectory: URL) -> URL {
        switch profile.installationKind {
        case .jsonHooks:
            return baseDirectory.appendingPathComponent("hooks.json")
        case .pluginFile:
            return baseDirectory.appendingPathComponent("plugin.swift")
        case .pluginDirectory:
            return baseDirectory.appendingPathComponent("plugin")
        case .hookDirectory:
            return baseDirectory.appendingPathComponent("hooks")
        case .tomlHooks:
            return baseDirectory.appendingPathComponent("hooks.toml")
        }
    }

    private static func customActivationConfigurationURL(for profile: ManagedHookClientProfile, baseDirectory: URL) -> URL? {
        guard profile.installationKind == .hookDirectory || profile.installationKind == .pluginFile else {
            return nil
        }
        return baseDirectory.appendingPathComponent("config.json")
    }

    private static func customActivationConfigurationURL(for profile: ManagedHookClientProfile, installedURL: URL) -> URL? {
        guard profile.installationKind == .hookDirectory || profile.installationKind == .pluginFile else {
            return nil
        }
        return installedURL.deletingLastPathComponent().appendingPathComponent("config.json")
    }
}
