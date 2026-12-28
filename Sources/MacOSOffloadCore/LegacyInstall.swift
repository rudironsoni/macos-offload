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

    private static let prefixes = ["io.github.rudironsoni.xcode-offload.", "io.github.rudironsoni.xcode-storage."]

    /// The agents of this home whose file this tool wrote. Any other file with such a name is
    /// somebody else's.
    var agents: [Agent] {
        Self.prefixes.flatMap { [$0 + "mounts-user", $0 + "device-store"] }.compactMap { label in
            let path = "\(config.home)/Library/LaunchAgents/\(label).plist"
            return isOurs(path, label: label) ? Agent(label: label, path: path) : nil
        }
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
            DoctorCheck(.warn, "Old agent \(agent.label) is still installed",
                        detail: "it works against the new one. Run macos-offload mounts repair --load")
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

    /// Runs `work` with the old agents stopped. They go for good when it succeeds, and start
    /// again when it fails.
    func retiringLegacyAgents(_ config: StorageConfig, dryRun: Bool, _ work: () throws -> [String]) throws -> [String] {
        let agents = LegacyInstall(config: config).agents
        let plan = agents.map { "Stop and remove the old agent \($0.label)" }
        if dryRun || agents.isEmpty { return try plan + work() }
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
