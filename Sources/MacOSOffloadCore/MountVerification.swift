import Darwin
import Foundation

public enum MountVerificationMode: String, Codable, Sendable {
    case user
    case system
    case e2e
}

public struct MountVerificationOptions: Sendable {
    public let mode: MountVerificationMode
    public let scratchRoot: String
    public let home: String
    public let toolPath: String
    public let runtime: String?
    public let deviceType: String?
    public let keepArtifacts: Bool
    public let allowSystem: Bool
    public let allowSimDelete: Bool
    public let bootTimeoutSeconds: Int

    public init(
        mode: MountVerificationMode,
        scratchRoot: String,
        home: String,
        toolPath: String,
        runtime: String? = nil,
        deviceType: String? = nil,
        keepArtifacts: Bool = false,
        allowSystem: Bool = false,
        allowSimDelete: Bool = false,
        bootTimeoutSeconds: Int = 1800
    ) {
        self.mode = mode
        self.scratchRoot = scratchRoot
        self.home = home
        self.toolPath = toolPath
        self.runtime = runtime
        self.deviceType = deviceType
        self.keepArtifacts = keepArtifacts
        self.allowSystem = allowSystem
        self.allowSimDelete = allowSimDelete
        self.bootTimeoutSeconds = bootTimeoutSeconds
    }
}

public struct MountVerification {
    private let runner: CommandRunning
    private let fileManager: FileManager

    public init(runner: CommandRunning = SystemCommandRunner(), fileManager: FileManager = .default) {
        self.runner = runner
        self.fileManager = fileManager
    }

    public func run(options: MountVerificationOptions, event: (String) -> Void) throws {
        let scratchRoot = try validatedScratchRoot(options.scratchRoot)
        let runID = timestampWithPID()
        let root = "\(scratchRoot)/macos-offload-verify-\(runID)"
        var pendingUninstall: [String]?
        var uninstallFailed = false
        var primaryError: Error?

        // e2e works on the real home. Refuse before anything is created or queued, so a refusal
        // leaves no scratch root behind and never runs uninstall against an existing install.
        if options.mode == .e2e {
            guard options.allowSimDelete else {
                throw CommandError("e2e verification requires --allow-sim-delete or MACOS_OFFLOAD_VERIFY_ALLOW_SIM_DELETE=1", exitCode: 77)
            }
            try refuseE2EUnlessHomeIsUnused(config: StorageConfig(root: root, home: options.home))
        }

        try fileManager.createDirectory(atPath: root, withIntermediateDirectories: true)

        event("==> verification mode: \(options.mode.rawValue)")
        event("==> scratch root: \(root)")

        func uninstall() throws {
            guard let command = pendingUninstall else {
                return
            }
            pendingUninstall = nil
            do {
                try runTool(command, toolPath: options.toolPath, event: event)
            } catch {
                uninstallFailed = true
                throw error
            }
        }

        do {
            switch options.mode {
            case .user:
                let home = "\(root)/home"
                try runTool(["mounts", "install", "--root", root, "--home", home, "--scope", "user", "--dry-run"], toolPath: options.toolPath, event: event)
                pendingUninstall = ["mounts", "uninstall", "--root", root, "--home", home, "--scope", "user"]
                try runTool(["mounts", "install", "--root", root, "--home", home, "--scope", "user"], toolPath: options.toolPath, event: event)
                try runTool(["mounts", "status", "--root", root, "--home", home, "--scope", "user", "--json"], toolPath: options.toolPath, event: event)
                try uninstall()

            case .system:
                throw CommandError(
                    "system mount verification is retired because CoreSimulator system paths must remain on the internal volume",
                    exitCode: 78
                )

            case .e2e:
                pendingUninstall = ["mounts", "uninstall", "--root", root, "--home", options.home, "--scope", "user", "--unload"]
                try runTool(["mounts", "install", "--root", root, "--home", options.home, "--scope", "user", "--load"], toolPath: options.toolPath, event: event)
                try runCommand("/usr/bin/xcrun", ["simctl", "list", "runtimes"], environment: defaultAppleToolEnvironment, event: event)
                try runCommand("/usr/bin/xcrun", ["simctl", "list", "devices", "available"], environment: defaultAppleToolEnvironment, event: event)
                try runCommand("/usr/bin/xcodebuild", ["-version"], environment: defaultAppleToolEnvironment, event: event)
                if let runtime = options.runtime, !runtime.isEmpty,
                   let deviceType = options.deviceType, !deviceType.isEmpty {
                    let name = "macos-offload-verify-\(runID)"
                    try runTool([
                        "sim", "recreate",
                        "--name", name,
                        "--device-type", deviceType,
                        "--runtime", runtime,
                        "--boot",
                        "--boot-timeout", "\(options.bootTimeoutSeconds)"
                    ], toolPath: options.toolPath, event: event)
                    try runCommand("/usr/bin/xcrun", ["simctl", "delete", name], environment: defaultAppleToolEnvironment, event: event)
                }
                try uninstall()
            }
        } catch {
            primaryError = error
        }

        // A step failed before the uninstall ran: run it once now. Its failure is recorded,
        // never swallowed, because it decides whether the scratch root may be deleted.
        do {
            try uninstall()
        } catch {
            event("cleanup failed: \(describe(error))")
        }

        var keepReasons: [String] = []
        if uninstallFailed {
            keepReasons.append("uninstall failed, so mounts or moved data may still be in place")
        }
        keepReasons += scratchRootContents(root: root)
        if options.mode == .e2e {
            let config = StorageConfig(root: root, home: options.home)
            // uninstall ignores a failed `launchctl bootout`, so check for ourselves: an agent
            // that is still loaded would mount the scratch images again after they are deleted.
            if itemExists(config.mountUserLaunchAgentPath) {
                keepReasons.append("\(config.mountUserLaunchAgentPath) still exists after uninstall")
            }
            keepReasons += launchAgentFindings(config: config)
            // Lifecycle files in the real home are removed last, and only when everything
            // else is clean, so a kept scratch root keeps the files that describe it.
            keepReasons += lifecycleFileProblems(config: config, removeOwn: keepReasons.isEmpty, event: event)
        }

        if !keepReasons.isEmpty {
            event("==> keeping verification artifacts at \(root)")
            keepReasons.forEach { event("    reason: \($0)") }
            var lines: [String] = []
            if let primaryError {
                lines.append(describe(primaryError))
            }
            lines.append("verification did not clean up; scratch root kept at \(root)")
            lines += keepReasons.map { "  - \($0)" }
            lines.append("The scratch root was not deleted. Inspect it, then remove it yourself.")
            throw CommandError(
                lines.joined(separator: "\n"),
                exitCode: (primaryError as? CommandError)?.exitCode ?? 70
            )
        }

        if options.keepArtifacts {
            event("==> keeping verification artifacts at \(root)")
        } else {
            event("==> cleaning verification artifacts at \(root)")
            do {
                try fileManager.removeItem(atPath: root)
            } catch where primaryError == nil {
                primaryError = error
            } catch {
                event("cleanup warning: \(error.localizedDescription)")
            }
        }

        if let primaryError {
            throw primaryError
        }

        event("==> mount verification passed")
    }

    // MARK: - e2e preflight

    private func refuseE2EUnlessHomeIsUnused(config: StorageConfig) throws {
        var findings: [String] = []

        for mount in ManagedMounts.user(config: config) {
            if let finding = managedPathFinding(mount.mountPoint) {
                findings.append(finding)
            }
        }

        let installFiles = [
            (config.mountUserLaunchAgentPath, "an installed LaunchAgent"),
            (config.userLaunchAgentPath, "a LaunchAgent from an older release"),
            (config.mountConfigurationPath, "the configuration of an existing install"),
            (config.mountStatePath, "the state of an existing install")
        ]
        for (path, meaning) in installFiles where itemExists(path) {
            findings.append("\(path) exists (\(meaning))")
        }

        findings += launchAgentFindings(config: config)

        do {
            let result = try runner.run("/sbin/mount", arguments: [], environment: [:])
            if result.succeeded {
                for mount in ManagedMounts.user(config: config)
                where TextParsers.mountLine(for: mount.mountPoint, in: result.stdout) != nil {
                    findings.append("\(mount.mountPoint) is a mount point right now")
                }
            } else {
                findings.append("cannot read the mount table (mount exited \(result.exitCode)), so mounted paths cannot be ruled out")
            }
        } catch {
            findings.append("cannot read the mount table (\(describe(error))), so mounted paths cannot be ruled out")
        }

        guard findings.isEmpty else {
            throw CommandError(
                ([
                    "refusing e2e verification: it installs into the real home (\(config.home)) and uninstalls again, which would disturb what is already there:"
                ] + findings.map { "  - \($0)" } + [
                    "Nothing was changed. e2e is only for a machine with no install and empty managed folders; use --mode user for a check that stays inside the scratch root."
                ]).joined(separator: "\n"),
                exitCode: 77
            )
        }
    }

    /// The agent label does not depend on the home, so an agent loaded from another home
    /// (for example with --home) is the same launchd job. Ask launchd, not only the disk.
    private func launchAgentFindings(config: StorageConfig) -> [String] {
        var findings: [String] = []
        for label in [config.mountUserLaunchAgentLabel, config.launchAgentLabel] {
            let target = "gui/\(getuid())/\(label)"
            do {
                let result = try runner.run("/bin/launchctl", arguments: ["print", target], environment: [:])
                if result.succeeded, result.stdout.contains(label) {
                    findings.append("LaunchAgent \(label) is loaded in this login session")
                }
            } catch {
                findings.append("cannot ask launchd about \(label) (\(describe(error))), so a loaded agent cannot be ruled out")
            }
        }
        return findings
    }

    /// Nil when the path is absent or an empty real directory; otherwise why it blocks e2e.
    private func managedPathFinding(_ path: String) -> String? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            return "\(path) cannot be inspected (\(error.localizedDescription))"
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?:
            do {
                let entries = try fileManager.contentsOfDirectory(atPath: path)
                return entries.isEmpty ? nil : "\(path) contains data (\(entries.count) item\(entries.count == 1 ? "" : "s"))"
            } catch {
                return "\(path) cannot be read (\(error.localizedDescription))"
            }
        case .typeSymbolicLink?:
            return "\(path) is a symbolic link"
        default:
            return "\(path) is not a directory"
        }
    }

    /// True for anything at the path, including a symbolic link whose target is missing.
    private func itemExists(_ path: String) -> Bool {
        do {
            _ = try fileManager.attributesOfItem(atPath: path)
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        } catch {
            return true
        }
    }

    // MARK: - cleanup guards

    /// e2e writes lifecycle files into the real home. When the run cleaned up fully (`removeOwn`),
    /// remove the ones that point at this run's scratch root so nothing refers to a deleted
    /// folder. Files that point anywhere else are never touched. Returns reasons to stop.
    private func lifecycleFileProblems(config: StorageConfig, removeOwn: Bool, event: (String) -> Void) -> [String] {
        var problems: [String] = []
        let configurationPath = config.mountConfigurationPath
        let statePath = config.mountStatePath

        if itemExists(configurationPath) {
            do {
                let configuration = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
                if let configuration, samePath(configuration.rootPath, config.root) {
                    if !removeOwn {
                        problems.append("\(configurationPath) still points to the scratch root and was left in place")
                    } else {
                        try fileManager.removeItem(atPath: configurationPath)
                        event("==> removed \(configurationPath) (it pointed to the scratch root)")
                    }
                } else {
                    problems.append("\(configurationPath) points to \(configuration?.rootPath ?? "an unknown root"), not the scratch root; it was left untouched")
                }
            } catch {
                problems.append("\(configurationPath) could not be read or removed (\(error.localizedDescription)); it was left in place")
            }
        }

        if itemExists(statePath) {
            let snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)
            if let snapshot, samePath(snapshot.rootPath, config.root) {
                if !removeOwn {
                    problems.append("\(statePath) still points to the scratch root and was left in place")
                } else {
                    do {
                        try fileManager.removeItem(atPath: statePath)
                        event("==> removed \(statePath) (it pointed to the scratch root)")
                    } catch {
                        problems.append("\(statePath) could not be removed (\(error.localizedDescription))")
                    }
                }
            } else {
                problems.append("\(statePath) does not point to the scratch root; it was left untouched")
            }
        }

        return problems
    }

    /// Reasons the scratch root must not be deleted: user data backed up into it, or disk
    /// images inside it that are still attached. "Cannot tell" counts as a reason.
    private func scratchRootContents(root: String) -> [String] {
        var reasons: [String] = []

        let backups = "\(root)/Xcode/UserBackups"
        if itemExists(backups) {
            switch firstNonDirectoryItem(under: backups) {
            case .found(let path):
                reasons.append("\(backups) holds backed-up user data (for example \(path)); backups are never deleted automatically")
            case .unreadable(let detail):
                reasons.append("\(backups) cannot be read (\(detail)), so it may hold backed-up user data")
            case .none:
                break
            }
        }

        do {
            let result = try runner.run("/usr/bin/hdiutil", arguments: ["info"], environment: [:])
            if result.succeeded {
                let attached = TextParsers.hdiutilImagePaths(under: root, in: result.stdout)
                if !attached.isEmpty {
                    reasons.append("disk images in it are still attached: \(attached.joined(separator: ", "))")
                }
            } else {
                reasons.append("cannot list attached disk images (hdiutil exited \(result.exitCode)), so images in it may still be attached")
            }
        } catch {
            reasons.append("cannot list attached disk images (\(describe(error))), so images in it may still be attached")
        }

        return reasons
    }

    private enum DirectoryScan {
        case none
        case found(String)
        case unreadable(String)
    }

    private func firstNonDirectoryItem(under path: String) -> DirectoryScan {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: path)
        } catch {
            return .unreadable(error.localizedDescription)
        }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            return .found(path)
        }
        let entries: [String]
        do {
            entries = try fileManager.contentsOfDirectory(atPath: path)
        } catch {
            return .unreadable(error.localizedDescription)
        }
        for entry in entries.sorted() {
            switch firstNonDirectoryItem(under: "\(path)/\(entry)") {
            case .none:
                continue
            case let result:
                return result
            }
        }
        return .none
    }

    private func samePath(_ lhs: String, _ rhs: String) -> Bool {
        func candidates(_ path: String) -> Set<String> {
            let standardized = (path as NSString).standardizingPath
            return [path, standardized, (standardized as NSString).resolvingSymlinksInPath]
        }
        return !candidates(lhs).isDisjoint(with: candidates(rhs))
    }

    private func describe(_ error: Error) -> String {
        (error as? CommandError)?.message ?? error.localizedDescription
    }

    private var defaultAppleToolEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    }

    private func runTool(_ arguments: [String], toolPath: String, event: (String) -> Void) throws {
        try runCommand(toolPath, arguments, environment: [:], event: event)
    }

    private func runCommand(_ executable: String, _ arguments: [String], environment: [String: String], event: (String) -> Void) throws {
        event("==> \(([executable] + arguments).map(\.shellQuoted).joined(separator: " "))")
        let result = try runner.run(executable, arguments: arguments, environment: environment)
        emit(result.stdout, event: event)
        emit(result.stderr, event: event)
        guard result.succeeded else {
            let detail = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw CommandError(detail.isEmpty ? "verification command failed: \(executable)" : detail, exitCode: result.exitCode)
        }
    }

    private func emit(_ output: String, event: (String) -> Void) {
        guard !output.isEmpty else {
            return
        }
        output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).forEach(event)
    }

    private func validatedScratchRoot(_ path: String) throws -> String {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let unsafe = ["/", "/Users", "/System", "/Library", "/Volumes"]
        guard !unsafe.contains(normalized) else {
            throw CommandError("refusing unsafe scratch root: \(normalized)", exitCode: 78)
        }
        return normalized
    }

    private func timestampWithPID() -> String {
        "\(timestamp())-\(getpid())"
    }

    private func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
