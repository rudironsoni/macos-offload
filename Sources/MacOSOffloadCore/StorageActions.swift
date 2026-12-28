import Darwin
import Foundation

public enum MountKind: String, Sendable {
    case devices
    case caches
}

public struct StorageActions {
    private let runner: CommandRunning
    private let fileManager: FileManager

    public init(runner: CommandRunning = SystemCommandRunner(), fileManager: FileManager = .default) {
        self.runner = runner
        self.fileManager = fileManager
    }

    public func initialize(config given: StorageConfig, createImages: Bool, dryRun: Bool) throws -> [String] {
        try MountOperation.requireClear(given)
        let config = try MountActions(runner: runner, fileManager: fileManager).resolvedConfig(given)
        if let root = try StorageTransfer.info(config.root), root.st_mode & S_IFMT != S_IFDIR {
            throw CommandError("invalid storage root: \(config.root)", exitCode: 78)
        }
        for directory in config.supportDirectories {
            let base = PathMatching.isDescendant(directory, of: config.root) ? config.root : config.home
            try StorageTransfer.checkPath(directory, below: base)
        }
        var actions: [String] = []

        for directory in config.supportDirectories {
            actions.append("mkdir -p \(directory.shellQuoted)")
            if !dryRun {
                try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
            }
        }

        if createImages {
            if !fileManager.fileExists(atPath: config.deviceStoreImage) {
                let images = DiskImageTool(runner: runner)
                actions.append(contentsOf: images.createPlan(
                    imagePath: config.deviceStoreImage,
                    size: "900g",
                    volumeName: "XcodeSimulatorDevices"
                ))
                if !dryRun {
                    try images.create(
                        imagePath: config.deviceStoreImage,
                        size: "900g",
                        volumeName: "XcodeSimulatorDevices",
                        fileManager: fileManager
                    )
                }
            }

        }

        return actions
    }

    public func mount(_ kind: MountKind, config: StorageConfig, dryRun: Bool) throws -> [String] {
        try deviceOperation(kind, config, dryRun: dryRun, attach: true)
    }

    public func unmount(_ kind: MountKind, config: StorageConfig, dryRun: Bool) throws -> [String] {
        try deviceOperation(kind, config, dryRun: dryRun, attach: false)
    }

    private func deviceOperation(_ kind: MountKind, _ given: StorageConfig, dryRun: Bool, attach: Bool) throws -> [String] {
        guard kind == .devices else {
            throw CommandError("system mounts are retired because CoreSimulator Caches must remain on the internal volume", exitCode: 78)
        }
        let actions = MountActions(runner: runner, fileManager: fileManager)
        func work() throws -> [String] {
            try MountOperation.requireClear(given)
            let config = try actions.resolvedConfig(given)
            guard let mount = try ManagedMounts.installed(config: config).first(where: { $0.id == "devices" }) else {
                throw CommandError("devices is not selected in this installation", exitCode: 78)
            }
            if attach {
                return try actions.mount(managedMount: mount, dryRun: dryRun, rollback: nil)
            }
            return try actions.unmount(managedMount: mount, dryRun: dryRun, unlock: false)
        }
        return try dryRun ? work() : MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
    }

    public func installShims(config given: StorageConfig, toolPath: String, dryRun: Bool) throws -> [String] {
        let config = try MountActions(runner: runner, fileManager: fileManager).scriptConfig(given)
        let templates = ShimTemplates.renderAll(config: config, toolPath: toolPath)
        var actions = ["mkdir -p \(config.shimDirectory.shellQuoted)"]

        if PathMatching.isDescendant(config.shimDirectory, of: config.home) {
            try StorageTransfer.checkPath(config.shimDirectory, below: config.home)
        }
        // Check the whole set before writing the first one.
        for template in templates {
            guard try Self.isOurs(template.name, config: config) != false else {
                throw CommandError("preserving unrelated or edited shim at \(config.shimDirectory)/\(template.name)", exitCode: 78)
            }
        }
        if !dryRun {
            try fileManager.createDirectory(atPath: config.shimDirectory, withIntermediateDirectories: true)
        }

        for template in templates {
            let path = "\(config.shimDirectory)/\(template.name)"
            actions.append("install shim \(path.shellQuoted)")
            if !dryRun { try write(template, at: path, config: config, toolPath: toolPath) }
        }

        return actions
    }

    /// A link to this tool, which reads its own name and starts faster than a script.
    /// Without the tool the link leads nowhere, and shells go on to the real one on PATH. A link
    /// cannot carry a home, so a folder that does not lead to the right one gets a script.
    private func write(_ template: ShimTemplate, at path: String, config: StorageConfig, toolPath: String) throws {
        let stage = config.shimDirectory + "/.offload-" + UUID().uuidString
        defer { unlink(stage) }
        if Self.canLink(path, config: config, toolPath: toolPath) {
            try fileManager.createSymbolicLink(atPath: stage, withDestinationPath: toolPath)
        } else {
            try template.body.write(toFile: stage, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stage)
        }
        guard try Self.isOurs(template.name, config: config) != false, rename(stage, path) == 0 else {
            throw CommandError("cannot update \(path)", exitCode: 78)
        }
    }

    private static func canLink(_ path: String, config: StorageConfig, toolPath: String) -> Bool {
        guard toolPath.hasPrefix("/"), (toolPath as NSString).lastPathComponent == "macos-offload",
              let home = WrapperCall(path: path)?.home else { return false }
        return PathMatching.same(home, config.home)
    }

    /// What to say after `install-shims` when nothing is installed. A link reads the disk from
    /// the saved configuration, so until there is one it uses no disk.
    public func shimNotice(config: StorageConfig, toolPath: String) throws -> [String] {
        guard Self.canLink(config.xcodebuildShim, config: config, toolPath: toolPath),
              try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) == nil else { return [] }
        return ["Nothing is installed yet, so the wrappers run the real tools without the disk. They do not use --root. To use the disk run: macos-offload setup"]
    }

    static func hasShims(config: StorageConfig) -> Bool {
        ["xcrun", "simctl", "xcodebuild"].contains { (try? isOurs($0, config: config)) == true }
    }

    /// Nil when there is nothing at the path.
    private static func isOurs(_ name: String, config: StorageConfig) throws -> Bool? {
        let path = config.shimDirectory + "/" + name
        guard let file = try StorageTransfer.info(path) else { return nil }
        if file.st_mode & S_IFMT == S_IFLNK { return ToolLaunchers.isLauncher(path) }
        guard file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1, file.st_uid == getuid(),
              file.st_size < 65536, let body = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return ShimTemplates.matchesInstalled(body, name: name, config: config)
    }

    /// Removes the wrappers in the shim folder, links and scripts. Says what it left.
    static func removeShims(config: StorageConfig) -> [String] {
        ["xcrun", "simctl", "xcodebuild"].compactMap { name in
            let path = config.shimDirectory + "/" + name
            do {
                guard let ours = try isOurs(name, config: config) else { return nil }
                guard ours else { return "Kept \(path), which is not from macos-offload" }
                guard unlink(path) == 0 else { throw CommandError(String(cString: strerror(errno))) }
                return "Remove the \(name) wrapper"
            } catch { return "Kept \(path): \((error as? CommandError)?.message ?? error.localizedDescription)" }
        }
    }

    public func installLaunchd(
        config: StorageConfig,
        toolPath: String,
        scope: LaunchdScope,
        load: Bool,
        dryRun: Bool
    ) throws -> [String] {
        if scope == .system {
            throw CommandError(
                "system mounts are retired because CoreSimulator system paths must remain on the internal volume",
                exitCode: 78
            )
        }
        try preflightSystemScope(scope: scope, dryRun: dryRun)

        let templates = MountLaunchdTemplates(config: config, toolPath: toolPath)
        var actions: [String] = []

        if scope == .user || scope == .all {
            try StorageTransfer.checkPath(config.home + "/Library/LaunchAgents", below: config.home)
            let agentDirectory = URL(fileURLWithPath: config.mountUserLaunchAgentPath).deletingLastPathComponent().path
            let logsDirectory = "\(config.home)/Library/Logs"
            actions.append("mkdir -p \(agentDirectory.shellQuoted) \(logsDirectory.shellQuoted)")
            actions.append("write \(config.mountUserLaunchAgentPath.shellQuoted)")
            actions.append("chmod 0644 \(config.mountUserLaunchAgentPath.shellQuoted)")

            if !dryRun {
                try validatePlist(templates.userAgentPlist, name: "user LaunchAgent")
                try fileManager.createDirectory(atPath: agentDirectory, withIntermediateDirectories: true)
                try fileManager.createDirectory(atPath: logsDirectory, withIntermediateDirectories: true)
                try templates.userAgentPlist.write(toFile: config.mountUserLaunchAgentPath, atomically: true, encoding: .utf8)
                try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.mountUserLaunchAgentPath)
            }

            if load {
                let uid = getuid()
                actions.append("launchctl bootout gui/\(uid) \(config.mountUserLaunchAgentPath.shellQuoted) || true")
                actions.append("launchctl bootstrap gui/\(uid) \(config.mountUserLaunchAgentPath.shellQuoted)")
                if !dryRun {
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "gui/\(uid)", config.mountUserLaunchAgentPath], environment: [:])
                    try runOrThrow(["/bin/launchctl", "bootstrap", "gui/\(uid)", config.mountUserLaunchAgentPath])
                }
            }
        }

        return actions
    }

    public func uninstallLaunchd(
        config: StorageConfig,
        scope: LaunchdScope,
        unload: Bool,
        dryRun: Bool
    ) throws -> [String] {
        try preflightSystemScope(scope: scope, dryRun: dryRun)

        var actions: [String] = []

        if scope == .user || scope == .all {
            try StorageTransfer.checkPath(config.home + "/Library/LaunchAgents", below: config.home)
            if unload {
                let uid = getuid()
                actions.append("launchctl bootout gui/\(uid) \(config.userLaunchAgentPath.shellQuoted) || true")
                if !dryRun {
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "gui/\(uid)", config.userLaunchAgentPath], environment: [:])
                }
            }

            actions.append("rm -f \(config.userLaunchAgentPath.shellQuoted)")
            if !dryRun {
                try MountActions(runner: runner).unlinkRecord(config.userLaunchAgentPath)
            }
        }

        if scope == .system || scope == .all {
            if unload {
                actions.append("launchctl bootout system \(config.systemLaunchDaemonPath.shellQuoted) || true")
                if !dryRun {
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "system", config.systemLaunchDaemonPath], environment: [:])
                }
            }

            actions.append("rm -f \(config.systemLaunchDaemonPath.shellQuoted)")
            actions.append("rm -f \(config.cacheHelperPath.shellQuoted)")
            if !dryRun {
                let actions = MountActions(runner: runner)
                try actions.unlinkRecord(config.systemLaunchDaemonPath)
                try actions.unlinkRecord(config.cacheHelperPath)
            }
        }

        return actions
    }

    private func preflightSystemScope(scope: LaunchdScope, dryRun: Bool) throws {
        guard !dryRun, scope == .system else {
            return
        }

        guard geteuid() == 0 else {
            throw CommandError("system launchd scope requires root. Re-run with sudo or use --scope user.", exitCode: 77)
        }
    }

    private func runOrThrow(_ command: [String]) throws {
        guard let executable = command.first else {
            throw CommandError("empty command")
        }

        let result = try runner.run(executable, arguments: Array(command.dropFirst()), environment: [:])
        guard result.succeeded else {
            let detail = [result.stderr, result.stdout]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            throw CommandError(detail.isEmpty ? "command failed: \(command.joined(separator: " "))" : detail)
        }
    }

    private func validatePlist(_ plist: String, name: String) throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("macos-offload-\(UUID().uuidString).plist")
        try plist.write(to: url, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: url)
        }

        let result = try runner.run("/usr/bin/plutil", arguments: ["-lint", url.path], environment: [:])
        guard result.succeeded else {
            let detail = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw CommandError("\(name) plist validation failed: \(detail)")
        }
    }
}

extension MountActions {
    /// What a full uninstall leaves on the SSD, and the commands that bring it back. Ask before
    /// the uninstall, which deletes the saved list. The commands name the disk for the same reason.
    public func leftAfterUninstall(config given: StorageConfig) -> [String] {
        guard let saved = (try? MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager)).flatMap({ $0 }),
              let installed = try? Components.installedIDs(saved: saved) else { return [] }
        var config = effectiveConfig(given)
        let away = !fileManager.fileExists(atPath: config.root)
        if away { config = config.replacingRoot(saved.rootPath) }

        // A component that was switched off earlier can have files there too.
        let earlier = saved.leftOnSSD ?? [:]
        var left = leftBehind(installed, config, saved)
        for (id, relative) in earlier where left[id] == nil && (away || fileManager.fileExists(atPath: config.root + "/" + relative)) {
            left[id] = relative
        }
        let ids = Components.all.map(\.id).filter { left[$0] != nil }
        var lines = ids.compactMap { id -> String? in
            guard let component = Components.component(id), let relative = left[id] else { return nil }
            return "  \(component.title) (\(id)): \(config.root)/\(relative)"
        }
        let names = (try? fileManager.contentsOfDirectory(atPath: config.xcodeRoot)) ?? []
        lines += names.filter { $0.hasSuffix(".app") }.sorted().map { "  \($0): \(config.xcodeRoot)/\($0)" }
        if (try? StorageTransfer.entries(config.mountUserBackupRoot))?.isEmpty == false {
            let size = DiskUsage.measure(config.mountUserBackupRoot, until: ContinuousClock.now + .seconds(10))
            lines.append("  Backups of your folders (\(size.text)): \(config.mountUserBackupRoot). Delete them yourself when you no longer need them.")
        }
        let reserve = (try? StorageTransfer.info(config.spaceReservePath)).flatMap { $0 }
        if let reserve { lines.append("  Reserve file (\(DiskUsage.text(reserve.st_size)), holds no data): \(config.spaceReservePath)") }
        guard !lines.isEmpty else { return [] }

        let place = " --root " + config.root.shellQuoted + (PathMatching.same(config.home, NSHomeDirectory()) ? "" : " --home " + config.home.shellQuoted)
        lines.insert(away ? "The SSD is not connected. Your files stay on it, and these commands need it:" : "Your files are still on the SSD:", at: 0)
        // Both fill the same place on this Mac.
        let usable = ids.filter { $0 != "runtime-image" || !ids.contains("runtimes") }
        if !usable.isEmpty {
            // One folder with files stops the whole command.
            let filled = usable.filter { !localFolderIsEmpty($0, config) }
            let policy: String = filled.isEmpty ? "" : " --backup-only"
            let command: String = Components.installCommand(usable) + policy + " --load" + place
            lines.append("To use them again: " + command)
            if !filled.isEmpty {
                lines.append("  The folder on this Mac also has files for: \(filled.joined(separator: ", ")). That command moves them to \(config.mountUserBackupRoot).")
            }
        }
        for tool in ToolStorage.all {
            // A folder that the user adopted has to be named again.
            guard let relative = left[tool.id], !["Tools/" + tool.id, "Tools/" + tool.id + ".noindex"].contains(relative) else { continue }
            let folder = (config.root + "/" + relative).shellQuoted
            lines.append("  Then for \(tool.id): macos-offload tools adopt \(tool.id) \(folder)" + place)
        }
        let images = usable.filter { id in Components.mounts(ids: [id], config: config).contains { !$0.readOnlyRuntime } }
        if !images.isEmpty {
            let choice = images == usable ? " --unload" : " --only " + images.joined(separator: ",")
            lines.append("To move \(images.joined(separator: ", ")) back to this Mac: run that first, then macos-offload mounts restore" + choice + place)
        }
        if reserve != nil { lines.append("To delete the reserve file: macos-offload mounts reserve --release" + place) }
        return lines
    }
}
