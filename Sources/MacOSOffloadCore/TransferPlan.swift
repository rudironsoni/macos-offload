import Foundation

extension Components {
    /// "a, b. To add: macos-offload mounts install --only a,b"
    static func toAdd(_ ids: [String]) -> String {
        let risky = ids.contains { component($0)?.tier == .yolo }
        return "\(ids.joined(separator: ", ")). To add: macos-offload mounts install\(risky ? " --profile yolo" : "") --only \(ids.joined(separator: ","))"
    }

    /// For data that nothing can download or build again.
    static func backupNotice(_ ids: [String]) -> String? {
        let names = [ids.contains("archives") ? "Archives" : nil,
                     ids.contains("devices") || ids.contains("test-devices") ? "simulator data" : nil].compactMap { $0 }
        guard let first = names.first else { return nil }
        let title = first.prefix(1).uppercased() + first.dropFirst() + names.dropFirst().map { " and " + $0 }.joined()
        return title + " cannot be made again. The image and its backup are both on this one SSD, "
            + "and a backup of only this Mac no longer covers them. Keep another backup of the SSD."
    }
}

extension MountActions {
    /// What a restore does not bring back. Files of an optional tool that would stay behind stop
    /// a real run until the user accepts it.
    func staysOnSSD(_ ids: [String], config: StorageConfig, saved: MountConfiguration, whole: Bool,
                    accepted: Bool, dryRun: Bool) throws -> [String] {
        // A folder that cannot be read counts as full.
        func holdsFiles(_ path: String) -> Bool {
            if let names = try? StorageTransfer.entries(path) { return !names.isEmpty }
            return fileManager.fileExists(atPath: path)
        }
        var plans: [String] = []
        var stores: [String] = []
        for tool in ToolStorage.all where ids.contains(tool.id) {
            let path = try tool.directory(config, saved)
            let filled = holdsFiles(path)
            let advice = ["docker", "orbstack"].contains(tool.id) ? "Move them back in the product first." : "Use tools export first to copy them back."
            plans.append("Stop redirecting \(tool.id)" + (filled ? " and leave its files on the SSD at \(path). \(advice)" : ". It has no files on the SSD."))
            // The npm cache is optional, but npm downloads it again.
            if filled, tool.tier == .yolo, tool.id != "npm" { stores.append("\(tool.id) (\(path)). \(advice)") }
        }
        if ids.contains("runtime-installers"), holdsFiles(config.runtimeInstallers) {
            plans.append("Runtime installers stay on the SSD at \(config.runtimeInstallers)")
        }
        if whole {
            let apps = ((try? fileManager.contentsOfDirectory(atPath: config.xcodeRoot)) ?? []).sorted()
                .filter { $0.hasSuffix(".app") && holdsFiles(config.xcodeRoot + "/" + $0) }
            plans += apps.map { "\($0) stays on the SSD at \(config.xcodeRoot)/\($0)" }
        }
        guard !stores.isEmpty, !accepted else { return plans }
        guard dryRun else {
            throw CommandError((["A restore would leave these files on the SSD, and this Mac would no longer use them:"]
                + stores.map { "  " + $0 } + ["To restore anyway and leave them there, add --leave-on-ssd. Nothing was changed."]).joined(separator: "\n"), exitCode: 78)
        }
        return plans + ["The real run stops because of these files until you add --leave-on-ssd: " + stores.joined(separator: " ")]
    }
}
