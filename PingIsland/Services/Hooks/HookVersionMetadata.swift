import Foundation

/// Version metadata management for hook installations.
enum HookVersionMetadata {
    private static let installedVersionDefaultsKey = "HookInstaller.installedVersion.v1"
    private static let versionMetadataDefaultsKey = "HookInstaller.versionMetadata.v1"
    private static let firstLaunchDefaultsKey = "HookInstaller.isFirstLaunch.v1"

    struct VersionMetadata: Codable {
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
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func persistValue<T: Encodable>(_ value: T?, defaults: UserDefaults, key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    static func checkAndMarkFirstLaunch(
        defaults: UserDefaults = .standard,
        markPresentationOnboardingPending: (() -> Void)? = nil
    ) -> Bool {
        if defaults.string(forKey: installedVersionDefaultsKey) != nil {
            return false
        }

        defaults.set(true, forKey: firstLaunchDefaultsKey)
        if let markPresentationOnboardingPending {
            markPresentationOnboardingPending()
        } else {
            defaults.set(true, forKey: AppSettingsDefaultKeys.presentationModeOnboardingPending)
        }
        return true
    }

    static func updateVersionMetadata() {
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

    static func isFreshInstall() -> Bool {
        return UserDefaults.standard.string(forKey: installedVersionDefaultsKey) == nil
    }

    static func getInstalledVersion() -> String? {
        return UserDefaults.standard.string(forKey: installedVersionDefaultsKey)
    }
}
