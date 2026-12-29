import Foundation

/// mounts.json is gone, but a part of the install that it described is still here. Going on would
/// leave images attached that nobody knows about any more.
struct MissingSavedState {
    static let label = "Saved state missing"
    let images: [ManagedMount]
    let hasAgent: Bool
    let config: StorageConfig

    /// Nil when there is a saved list, or nothing of ours. Without a given root the attached images
    /// or the agent file tell where it was.
    static func find(home: String, root: String?, state: MountStateReading) throws -> MissingSavedState? {
        let given = StorageConfig(root: root ?? "/Volumes/-", home: home)
        guard try MountLifecycleFiles.loadConfiguration(config: given, fileManager: .default) == nil else { return nil }
        let agent = try StorageTransfer.info(given.mountUserLaunchAgentPath) != nil
        let attachments = try state.attachments()
        // Another home can have the same SSD, and its images then have the same paths. The folder where
        // one is mounted tells whose it is. Without one it is ours when this home had an install.
        let hadInstall = try agent || StorageTransfer.info(given.mountStatePath) != nil
        let table = try state.mounts()
        var found: String?
        let images = ManagedMounts.catalogue(config: given).filter { mount in
            let below = mount.imagePath.dropFirst(given.root.count)
            return attachments.contains { attachment in
                let isSame = PathMatching.same(attachment.imagePath, mount.imagePath)
                if isSame, attachment.mountPoints.isEmpty { return hadInstall || table.entry(at: mount.mountPoint) != nil }
                // Or our folder and our file name, on a disk that is not the given one.
                guard isSame || attachment.imagePath.hasSuffix(below),
                      attachment.mountPoints.contains(where: { PathMatching.same($0, mount.mountPoint) }) else { return false }
                if !isSame { found = found ?? String(attachment.imagePath.dropLast(below.count)) }
                return true
            }
        }
        guard agent || !images.isEmpty else { return nil }
        return MissingSavedState(images: images, hasAgent: agent, config: given.replacingRoot(root ?? found ?? agentRoot(given) ?? given.root))
    }

    private static func agentRoot(_ config: StorageConfig) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: config.mountUserLaunchAgentPath)),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String],
              let option = arguments.firstIndex(of: "--root"), option + 1 < arguments.count else { return nil }
        return arguments[option + 1]
    }

    var isMoreThanClassic: Bool { hasAgent || !Set(images.map(\.id)).isSubset(of: Components.classicIDs) }

    var detail: String {
        let ids = images.map(\.id)
        let what = ids.isEmpty ? "The agent file is still at \(config.mountUserLaunchAgentPath)."
            : "Still attached: \(ids.joined(separator: ", "))."
        let only = ids.isEmpty ? "COMPONENTS" : ids.joined(separator: ",")
        return "\(config.mountConfigurationPath) is gone. \(what) Nothing was removed. To save the list again, name everything that was installed: "
            + "macos-offload mounts repair --load\(Components.needsYolo(ids) ? " --profile yolo" : "") --only \(only) --root \(config.root.shellQuoted) --home \(config.home.shellQuoted)"
    }

    var check: DoctorCheck {
        var check = DoctorCheck(.fail, Self.label, detail: detail)
        check.isAboutThisMac = true
        return check
    }
    var error: CommandError { CommandError("\(Self.label.lowercased()): \(detail)", exitCode: 78) }
}

extension MountActions {
    func missingSavedState(_ config: StorageConfig) throws -> MissingSavedState? {
        try MissingSavedState.find(home: config.home, root: config.root, state: state)
    }

    /// Why there is no saved list. Before the first install that is no surprise.
    func notInstalled(_ config: StorageConfig) throws -> CommandError {
        try missingSavedState(config)?.error ?? CommandError("nothing is installed for \(config.home)", exitCode: 78)
    }
}
