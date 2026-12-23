import Foundation

/// iSH 的独立配置域。键名固定以 `ish.` 开头，避免污染 Apelin 其他环境设置。
struct IshSettings: Codable, Equatable, Sendable {
    var enabled = false
    var environmentVersion = ""
    var environmentURL = ""
    var expectedSHA256 = ""
    var dataDirectory = ""
    var softwareSource = ""
    var workingDirectory = ""
    var startupCommand = "/bin/sh"
    var environmentVariables: [String: String] = [:]

    static let defaultDataDirectory = DataFolder.app.ish.path
    static let defaultsKey = "ish.settings.v1"

    static var current: IshSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let value = try? JSONDecoder().decode(Self.self, from: data)
        else {
            var value = Self()
            value.dataDirectory = defaultDataDirectory
            return value
        }
        return value.dataDirectory.isEmpty ? value.withDataDirectory(defaultDataDirectory) : value
    }

    func save(to defaults: UserDefaults = .standard) {
        var value = self
        if value.dataDirectory.isEmpty { value.dataDirectory = Self.defaultDataDirectory }
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    func withDataDirectory(_ directory: String) -> Self {
        var value = self
        value.dataDirectory = directory
        return value
    }

    var environment: [String: String] {
        environmentVariables.reduce(into: [String: String]()) { result, item in
            let key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !key.contains("=") else { return }
            result[key] = item.value
        }
    }

    var manifest: IshEnvironmentManifest? {
        guard !environmentURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !environmentVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let expectedSHA256 = IshEnvironmentManifest.normalizedDigest(expectedSHA256)
        else { return nil }
        return IshEnvironmentManifest(
            version: environmentVersion.trimmingCharacters(in: .whitespacesAndNewlines),
            archiveURL: environmentURL.trimmingCharacters(in: .whitespacesAndNewlines),
            sha256: expectedSHA256,
            softwareSource: softwareSource.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
