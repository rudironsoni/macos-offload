import Darwin
import Foundation

/// What versions before the rename to macos-offload left behind. Up to 0.3.2 the name was
/// xcode-offload, in 0.1.0 and 0.2.0 xcode-storage.
struct LegacyInstall {
    struct Agent: Equatable {
        let label: String
        let path: String
    }

    let config: StorageConfig
    /// In front of the system folders. Only tests set it.
    var system = ""

    /// How to ask this Mac what still runs. Only tests set it.
    struct Mac: Sendable {
        var runner: any CommandRunning = SystemCommandRunner()
        var state: any MountStateReading = SystemMountState()
    }
    @TaskLocal static var mac = Mac()

    private static let prefixes = ["io.github.rudironsoni.xcode-offload.", "io.github.rudironsoni.xcode-storage."]
    private static let labels = prefixes.flatMap { [$0 + "mounts-user", $0 + "device-store"] }

    private func path(_ label: String) -> String { "\(config.home)/Library/LaunchAgents/\(label).plist" }

    /// The agents of this home whose file this tool wrote. Any other file with such a name is
    /// somebody else's.
    var agents: [Agent] {
        Self.labels.compactMap { label in isOurs(path(label), label: label) ? Agent(label: label, path: path(label)) : nil }
    }

    /// Jobs that launchd still runs from a file of this home that is gone. The labels are the
    /// same for every home, so only the path tells whose job it is.
    func jobsWithoutFile(_ runner: any CommandRunning) throws -> [Agent] {
        try Self.labels.compactMap { label in
            let own = path(label)
            guard try StorageTransfer.info(own) == nil else { return nil }
            let result = try runner.run("/bin/launchctl", arguments: ["print", "gui/\(getuid())/\(label)"], environment: [:])
            // 113: no such job. 112: nobody is logged in, so nothing is loaded.
            guard result.succeeded || [112, 113].contains(result.exitCode) else {
                throw CommandError("cannot determine whether \(label) is loaded: \(result.stderr)", exitCode: 69)
            }
            let lines = result.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let isOwn = lines.contains { line in line.hasPrefix("path = ") && PathMatching.same(String(line.dropFirst(7)), own) }
            return isOwn ? Agent(label: label, path: own) : nil
        }
    }

    /// 0.3.2 and 0.3.3 left their saved disk behind when they were uninstalled. It counts only
    /// while a part of that install is there. What cannot be asked counts as there.
    func isLive(_ saved: MountConfiguration) -> Bool {
        if !agents.isEmpty { return true }
        guard let attached = try? Self.mac.state.attachments(), let jobs = try? jobsWithoutFile(Self.mac.runner) else { return true }
        let mounts = Components.mounts(ids: Components.classicIDs, config: config.replacingRoot(saved.rootPath))
        return !jobs.isEmpty || mounts.contains { attached.contains(imagePath: $0.imagePath, mountedAt: $0.mountPoint) }
    }

    private func isOurs(_ path: String, label: String) -> Bool {
        guard (try? StorageTransfer.checkPath((path as NSString).deletingLastPathComponent, below: config.home)) != nil,
              let node = try? StorageTransfer.info(path), node.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              plist["Label"] as? String == label,
              let arguments = plist["ProgramArguments"] as? [String], arguments.count > 3 else { return false }
        let commands: [[String]] = [["mounts", "agent"], ["mounts", "repair"], ["mount", "devices"]]
        guard commands.contains(Array(arguments[1...2])),
              let home = arguments.firstIndex(of: "--home"), home + 1 < arguments.count else { return false }
        return PathMatching.same(arguments[home + 1], config.home)
    }

    /// Files that only an administrator can remove.
    var systemFiles: [String] {
        Self.prefixes.flatMap { prefix in
            ["caches", "mounts-system"].map { "\(system)/Library/LaunchDaemons/\(prefix)\($0).plist" }
                + ["mount-coresimulator-caches", "mounts-system"].map { "\(system)/Library/PrivilegedHelperTools/\(prefix)\($0)" }
        }.filter { path in ((try? StorageTransfer.info(path)) ?? nil) != nil }
    }

    func checks() -> [DoctorCheck] {
        var checks = agents.map { agent in
            // 113: no such job.
            let print = try? Self.mac.runner.run("/bin/launchctl", arguments: ["print", "gui/\(getuid())/\(agent.label)"], environment: [:])
            return DoctorCheck(.warn, "Old agent \(agent.label) is still installed",
                        detail: "it works against the new one. Run macos-offload mounts repair --load"
                            + (print?.exitCode == 113 ? ". It does not run now. To only start it again: macos-offload mounts recover" : ""))
        }
        let files = systemFiles
        if !files.isEmpty {
            checks.append(DoctorCheck(.warn, "Old agent files of the system are still installed",
                detail: "run sudo rm -f \(files.map(\.shellQuoted).joined(separator: " ")), then restart the Mac"))
        }
        return checks
    }

    /// 0.3.2 saved the disk here. Older versions saved nothing.
    static func configurationPath(_ config: StorageConfig) -> String {
        "\(config.home)/Library/Application Support/xcode-offload/mounts.json"
    }

    static func records(_ config: StorageConfig) -> [String] {
        [configurationPath(config), "\(config.home)/Library/Application Support/xcode-offload/mount-state.json"]
    }
}

extension MountActions {
    /// Stops the old agents and returns the ones that ran.
    func stopLegacyAgents(_ agents: [LegacyInstall.Agent]) throws -> [LegacyInstall.Agent] {
        var stopped: [LegacyInstall.Agent] = []
        for agent in agents {
            let target = "gui/\(getuid())/\(agent.label)"
            func isLoaded() throws -> Bool {
                try runner.run("/bin/launchctl", arguments: ["print", target], environment: [:]).succeeded
            }
            guard try isLoaded() else { continue }
            _ = try runner.run("/bin/launchctl", arguments: ["bootout", target], environment: [:])
            stopped.append(agent)
            // launchd kills a process that ignores the request after 20 seconds.
            let deadline = Date().addingTimeInterval(25)
            while try isLoaded() {
                guard Date() < deadline else {
                    startLegacyAgents(stopped)
                    throw CommandError("the old agent \(agent.label) does not stop", exitCode: 78)
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        return stopped
    }

    func startLegacyAgents(_ agents: [LegacyInstall.Agent]) {
        for agent in agents {
            _ = try? runner.run("/bin/launchctl", arguments: ["bootstrap", "gui/\(getuid())", agent.path], environment: [:])
        }
    }

    /// Starts the old agents that a killed compact, eject or restore left stopped. Never next to
    /// the new agent, which replaces them.
    func resumeLegacyAgents(_ config: StorageConfig, dryRun: Bool) throws -> [String] {
        guard try StorageTransfer.info(config.mountUserLaunchAgentPath) == nil else { return [] }
        func isLoaded(_ agent: LegacyInstall.Agent) throws -> Bool {
            try runner.run("/bin/launchctl", arguments: ["print", "gui/\(getuid())/\(agent.label)"], environment: [:]).succeeded
        }
        let stopped = try LegacyInstall(config: config).agents.filter { try !isLoaded($0) }
        if !dryRun {
            startLegacyAgents(stopped)
            for agent in stopped where try !isLoaded(agent) {
                throw CommandError("the old agent \(agent.label) does not start. Run macos-offload mounts repair --load, which replaces it.", exitCode: 78)
            }
        }
        return stopped.map { "Start the old agent \($0.label) again" }
    }

    /// Runs `work` with the old agents stopped, and starts them again. They have a lock of their
    /// own, and mount every image that they find detached.
    func pausingLegacyAgents(_ config: StorageConfig, _ work: () throws -> [String]) throws -> [String] {
        let stopped = try stopLegacyAgents(LegacyInstall(config: config).agents)
        defer { startLegacyAgents(stopped) }
        return try work()
    }

    /// An old agent mounts the components of its own list again, whatever this version saves.
    func requireNoLegacyAgents(_ config: StorageConfig) throws {
        guard let agent = LegacyInstall(config: config).agents.first else { return }
        throw CommandError("the old agent \(agent.label) would mount it again. Run macos-offload mounts repair --load first, "
            + "which replaces that agent. Nothing was changed.", exitCode: 78)
    }

    /// Runs `work` with the old agents stopped. They go for good when it succeeds, and start
    /// again when it fails.
    func retiringLegacyAgents(_ config: StorageConfig, dryRun: Bool, _ work: () throws -> [String]) throws -> [String] {
        let old = LegacyInstall(config: config)
        // Without an answer from launchd there is no job to stop.
        let orphans = (try? old.jobsWithoutFile(runner)) ?? []
        let agents = old.agents + orphans
        let plan = agents.map { "Stop and remove the old agent \($0.label)" }
        if dryRun || agents.isEmpty { return try plan + work() }
        // Such a job is all that makes the old record count, and it cannot be started again.
        if !orphans.isEmpty, try StorageTransfer.info(config.mountConfigurationPath) == nil,
           let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) {
            try MountLifecycleFiles.write(configuration: saved, config: config, fileManager: fileManager)
        }
        let stopped = try stopLegacyAgents(agents)
        let result: [String]
        do { result = try work() } catch {
            startLegacyAgents(stopped)
            throw error
        }
        for agent in agents { try unlinkRecord(agent.path) }
        return plan + result
    }
}
