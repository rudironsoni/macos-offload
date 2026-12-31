import Foundation

/// Folders that the user moved in Xcode > Settings > Locations. This tool only covers the usual ones.
enum XcodeLocations {
    private static let settings = [
        (id: "derived-data", name: "DerivedData", key: "IDECustomDerivedDataLocation"),
        (id: "archives", name: "Archives", key: "IDECustomDistributionArchivesLocation")
    ]

    /// Reads the settings and never changes them.
    static func places(_ ids: [String], config: StorageConfig, runner: CommandRunning) -> [String] {
        settings.filter { ids.contains($0.id) }.compactMap { setting -> String? in
            guard let value = read(setting.key, home: config.home, runner: runner) else { return nil }
            let way = "To use the usual folder, choose Default in Xcode > Settings > Locations."
            guard value.hasPrefix("/") || value.hasPrefix("~") else {
                return "Xcode keeps \(setting.name) in the folder \(value) beside each project. This move does not free that space. \(way)"
            }
            let path = value.hasPrefix("~/") ? config.home + value.dropFirst() : (value as NSString).expandingTildeInPath
            let usual = Components.component(setting.id)?.mounts(config: config).first?.mountPoint
            guard usual.map({ PathMatching.same($0, path) }) != true else { return nil }
            let bytes = DiskUsage.bytes(path)
            let size = bytes > 0 ? " (\(DiskUsage.text(bytes)))" : ""
            return "Xcode keeps \(setting.name) in \(path)\(size), not in the usual folder. This move does not free that space. \(way)"
        }
    }

    private static func read(_ key: String, home: String, runner: CommandRunning) -> String? {
        var domain = "com.apple.dt.Xcode"
        if !PathMatching.same(home, NSHomeDirectory()) {
            domain = home + "/Library/Preferences/com.apple.dt.Xcode"
            guard FileManager.default.fileExists(atPath: domain + ".plist") else { return nil }
        }
        let result = try? runner.run("/usr/bin/defaults", arguments: ["read", domain, key], environment: [:], timeoutSeconds: 10)
        guard let result, result.succeeded else { return nil }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
