import Darwin
import Foundation

public struct XcodesCompatibilityActions {
    let runner: CommandRunning
    let fileManager: FileManager
    let environment: [String: String]
    /// Runs a tool with the terminal attached, so that it can ask for a sign-in itself.
    let attached: (String, [String], [String: String]) throws -> Int32
    /// Where the Xcodes of this Mac are.
    var places = XcodePlaces()
    /// Looks after the mounts during an import or a long copy. Only tests set it.
    var saver: MountActions?
    /// The free space for a runtime from Apple's image. Only tests set it.
    var freeBytes: (String) throws -> Int64 = SpaceReserve.volumeFreeBytes
    /// Gets a line when a part starts that takes minutes.
    public var onStep: ((String) -> Void)?

    public init(
        runner: CommandRunning = SystemCommandRunner(),
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        attached: ((String, [String], [String: String]) throws -> Int32)? = nil
    ) {
        self.attached = attached ?? { try SystemCommandRunner().runAttached($0, arguments: $1, environment: $2) }
        self.runner = runner
        self.fileManager = fileManager
        self.environment = environment
    }

    public func installProfile(
        config: StorageConfig,
        toolPath: String,
        load: Bool,
        dryRun: Bool,
        localData: LocalDataPolicy = .requireChoice,
        shell: Bool = false, app: Bool = false
    ) throws -> [String] {
        if app && !dryRun { try XcodesSettings(config: config, runner: runner).closed() }
        var undo: (() throws -> Void)?
        return try MountActions(runner: runner, fileManager: fileManager).install(
            config: config,
            toolPath: toolPath,
            scope: .user,
            load: load,
            dryRun: dryRun,
            localData: localData,
            beforeCommit: {
                let current = try dryRun ? config : MountActions(runner: runner).resolvedConfig(config)
                return try XcodesSettings(config: current, runner: runner).configure(shell: shell, app: app, dryRun: dryRun) { undo = $0 }
            },
            rollbackSetup: { try undo?() }
        )
    }

    public func removeSettings(config: StorageConfig, dryRun: Bool) throws -> [String] {
        let settings = XcodesSettings(config: config, runner: runner)
        if dryRun { return try settings.remove(dryRun: true) }
        return try MountLifecycleFiles.withLock(config: config, fileManager: fileManager) {
            try settings.remove(dryRun: false)
        }
    }

    public func installEnvironment(directory: String, config: StorageConfig? = nil, dryRun: Bool) throws -> [String] {
        let normalizedDirectory = URL(fileURLWithPath: directory).standardizedFileURL.path
        let place = config ?? StorageConfig(root: normalizedDirectory, home: NSHomeDirectory())
        if let plan = try managedSettings(normalizedDirectory, place, dryRun: dryRun) { return plan }
        let command = launchctlSetenvCommand(directory: normalizedDirectory)
        if !dryRun {
            try runOrThrow(command)
        }
        return [
            command.map(\.shellQuoted).joined(separator: " "),
            "export XCODES_DIRECTORY=\(normalizedDirectory.shellQuoted)"
        ]
    }

    /// The agent clears a value on the SSD when the disk goes away, and only a value that is in
    /// the record. Nil for a folder on this Mac, which needs neither.
    private func managedSettings(_ directory: String, _ given: StorageConfig, dryRun: Bool) throws -> [String]? {
        let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager)
        let ready = saved.map { saved in Result { try XcodesSettings(config: given.replacingRoot(saved.rootPath), runner: runner).ready() } }
        // The SSD can have another name today, and the user can give the old one or the new one.
        let names = [saved.map { given.replacingRoot($0.rootPath) }, try? ready?.get()].compactMap { $0 }
        if let ready, try names.contains(where: { try PathMatching.same(directory, $0.appsDirectory()) }) {
            guard geteuid() != 0 else { throw CommandError("run this without sudo, so that it is set for your own login", exitCode: 64) }
            let config: StorageConfig
            do { config = try ready.get() } catch {
                throw CommandError("the Xcode folder of macos-offload is not ready, so nothing was set. Connect the SSD and run the command again. "
                    + "If it is connected: macos-offload mounts repair\nReason: \((error as? CommandError)?.message ?? error.localizedDescription)", exitCode: 69)
            }
            let settings = XcodesSettings(config: config, runner: runner)
            if dryRun { return try settings.configure(shell: false, app: false, dryRun: true) }
            let plan = try MountLifecycleFiles.withLock(config: config, fileManager: fileManager) {
                // The record can still have the old name of the disk.
                try settings.refresh()
                return try settings.configure(shell: false, app: false, dryRun: false)
            }
            guard !fileManager.fileExists(atPath: config.mountUserLaunchAgentPath) else { return plan }
            return plan + ["Nothing clears it when the SSD is away until the agent runs: macos-offload mounts repair --load"]
        }
        guard let folder = try StorageTransfer.info(directory), folder.st_mode & S_IFMT == S_IFDIR else {
            throw CommandError("no folder at \(directory). Create it first, or connect its disk.", exitCode: 66)
        }
        let isOnRoot = given.root != "/" && !PathMatching.same(given.root, directory) && PathMatching.isDescendant(directory, of: given.root)
        guard !isOnRoot, try StorageTransfer.info(given.home)?.st_dev == folder.st_dev else {
            throw CommandError("\(directory) is on another disk, and nothing would clear the setting when that disk is away. "
                + "For the SSD of macos-offload run macos-offload xcodes install-profile.", exitCode: 78)
        }
        return nil
    }

    public func doctor(config: StorageConfig, requireXcodes: Bool, strict: Bool) -> DoctorReport {
        let config = MountActions(runner: runner).effectiveConfig(config)
        let directory = (try? config.appsDirectory()) ?? config.xcodeRoot
        var checks = [pathExists(directory, label: "External Xcode applications directory exists")]
        checks.append(xcodesExecutableCheck(requireXcodes: requireXcodes))
        let aria2 = findExecutable("aria2c")
        checks.append(DoctorCheck(aria2 == nil ? .warn : .pass, "aria2 downloads straight to the SSD",
                                  detail: aria2 ?? "Without it xcodes keeps a running download on the internal disk. Run brew install aria2"))
        checks += XcodesSettings(config: config, runner: runner).checks(strict: strict)
        checks.append(xcodesDirectoryEnvironmentCheck(expectedDirectory: directory, strict: strict))
        checks.append(xcodeSelectCheck(config, strict: strict))
        if let check = developerDirCheck(config, strict: strict) { checks.append(check) }
        guard let folder = developerFolder(config) else {
            checks.append(DoctorCheck(strict ? .fail : .warn, "No Xcode for xcodebuild and simctl", detail: LocalXcode.notFound.message))
            return DoctorReport(checks: checks)
        }
        checks.append(appleToolCheck(executable: "/usr/bin/xcrun", arguments: ["-f", "xcodebuild"], developer: folder, label: "xcrun resolves xcodebuild"))
        checks.append(appleToolCheck(executable: "/usr/bin/xcodebuild", arguments: ["-version"], developer: folder, label: "xcodebuild responds"))
        let profiles = (try? ManagedMounts.installed(config: config).profileArguments(config)) ?? []
        checks.append(simctlRuntimeCheck(profiles: profiles, developer: folder))
        checks.append(appleToolCheck(executable: "/usr/bin/xcrun", arguments: ["simctl"] + profiles + ["list", "devices", "available"],
                                     developer: folder, label: "simctl devices responds"))
        return DoctorReport(checks: checks)
    }

    func developerFolder(_ config: StorageConfig) -> String? {
        LocalXcode.developerFolder(config: config, runner: runner, environment: environment, places: places)
    }

    private func pathExists(_ path: String, label: String) -> DoctorCheck {
        fileManager.fileExists(atPath: path)
            ? DoctorCheck(.pass, label, detail: path)
            : DoctorCheck(.fail, label.replacingOccurrences(of: " exists", with: " missing"), detail: path)
    }

    private func xcodesExecutableCheck(requireXcodes: Bool) -> DoctorCheck {
        if let path = findExecutable("xcodes") {
            return DoctorCheck(.pass, "xcodes executable is available", detail: path)
        }
        return DoctorCheck(
            requireXcodes ? .fail : .warn,
            requireXcodes ? "xcodes executable is missing" : "xcodes executable is optional",
            detail: "Install xcodes or omit --require-xcodes."
        )
    }

    private func xcodesDirectoryEnvironmentCheck(expectedDirectory: String, strict: Bool) -> DoctorCheck {
        guard let actual = environment["XCODES_DIRECTORY"], !actual.isEmpty else {
            return DoctorCheck(
                strict ? .fail : .warn,
                "XCODES_DIRECTORY is set for this process",
                detail: "Expected \(expectedDirectory)"
            )
        }

        let normalizedActual = URL(fileURLWithPath: actual).standardizedFileURL.path
        let normalizedExpected = URL(fileURLWithPath: expectedDirectory).standardizedFileURL.path
        if normalizedActual == normalizedExpected {
            return DoctorCheck(.pass, "XCODES_DIRECTORY points at managed Xcode apps", detail: normalizedExpected)
        }
        return DoctorCheck(.fail, "XCODES_DIRECTORY points at managed Xcode apps", detail: "\(normalizedActual), expected \(normalizedExpected)")
    }

    static let recovery = "sudo xcode-select -s /Library/Developer/CommandLineTools"

    func selectionWarning(_ config: StorageConfig) -> DoctorCheck? {
        let result = xcodeSelectCheck(config, strict: false)
        return result.status != .pass && result.detail?.contains("sudo xcode-select ") == true ? result : developerDirCheck(config, strict: false)
    }

    /// One line for a selected Xcode on the SSD and one for DEVELOPER_DIR, with the way off.
    /// Nil for any other state.
    public func selectionNotice(_ given: StorageConfig) -> String? {
        let config = MountActions(runner: runner).effectiveConfig(given)
        var lines: [String] = []
        if let result = try? systemSelection(), result.succeeded {
            let selected = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if isOnSSD(selected, config) { lines.append("Warning: the selected Xcode is on the SSD: \(selected). " + Self.wayOff()) }
        }
        if let folder = environment["DEVELOPER_DIR"], isOnSSD(folder, config) {
            lines.append("Warning: DEVELOPER_DIR is on the SSD: \(folder). " + Self.wayOffVariable)
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// What is selected for the whole Mac. xcode-select prints DEVELOPER_DIR unless it is empty.
    private func systemSelection() throws -> ProcessResult {
        try runner.run("/usr/bin/xcode-select", arguments: ["-p"], environment: appleToolEnvironment.merging(["DEVELOPER_DIR": ""]) { $1 })
    }

    private static let wayOffVariable = "git and clang stop working in this terminal after an unplug. Run unset DEVELOPER_DIR"

    private func isOnSSD(_ selected: String, _ config: StorageConfig) -> Bool {
        [config.root, config.appMount].contains { PathMatching.isDescendant(selected, of: $0) }
    }

    /// The Command Line Tools, or an Xcode on this Mac when they are not installed.
    static func wayOff(tools: String = LocalXcode.tools, applications: String = "/Applications") -> String {
        var command = recovery
        if !FileManager.default.fileExists(atPath: tools + "/usr/bin/git") {
            let line = LocalXcode.selectLine(in: applications)
            command = line.hasPrefix(": ") ? String(line.dropFirst(2)) : "xcode-select --install, and when it is done: " + recovery
        }
        return "git and clang stop working after an unplug, until you select something on this Mac. Run " + command
    }

    /// What goes in front of a command that uses one Xcode of the SSD.
    static func runCommand(_ app: String, _ config: StorageConfig) -> String {
        let home = PathMatching.same(config.home, NSHomeDirectory()) ? "" : " --home " + config.home.shellQuoted
        return "macos-offload xcodes run \(app.shellQuoted)\(home) -- "
    }

    /// A folder in DEVELOPER_DIR that does not exist breaks every Apple tool.
    private func developerDirCheck(_ given: StorageConfig, strict: Bool) -> DoctorCheck? {
        guard let folder = environment["DEVELOPER_DIR"], !folder.isEmpty else { return nil }
        guard fileManager.fileExists(atPath: folder) else {
            return DoctorCheck(.fail, "DEVELOPER_DIR is not there", detail: "\(folder)\nReconnect the SSD or run: unset DEVELOPER_DIR")
        }
        guard isOnSSD(folder, MountActions(runner: runner).effectiveConfig(given)) else { return nil }
        return DoctorCheck(strict ? .fail : .warn, "DEVELOPER_DIR is on the SSD", detail: "\(folder)\n" + Self.wayOffVariable)
    }

    private func xcodeSelectCheck(_ given: StorageConfig, strict: Bool) -> DoctorCheck {
        do {
            let result = try systemSelection()
            guard result.succeeded else {
                return DoctorCheck(.fail, "xcode-select reports selected developer directory", detail: commandDetail(result) + "\nIf the external Xcode is missing, run " + Self.recovery)
            }

            let selected = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else {
                return DoctorCheck(.fail, "xcode-select reports selected developer directory")
            }

            if selected != "/Library/Developer/CommandLineTools", !fileManager.fileExists(atPath: selected) {
                return DoctorCheck(.fail, "Selected Xcode is unavailable", detail: "\(selected)\nReconnect the SSD or run " + Self.recovery)
            }
            let config = MountActions(runner: runner).effectiveConfig(given)
            if isOnSSD(selected, config) {
                let app = selected.components(separatedBy: "/").first { $0.hasSuffix(".app") } ?? "Xcode.app"
                return DoctorCheck(strict ? .fail : .warn, "The selected Xcode is on the SSD",
                                   detail: "\(selected)\n\(Self.wayOff())\nTo use it for one command: \(Self.runCommand(app, config))COMMAND")
            }
            if selected == "/Library/Developer/CommandLineTools" || selected.hasPrefix("/Applications/") {
                return DoctorCheck(.pass, "xcode-select keeps internal tools available", detail: selected)
            }
            return DoctorCheck(
                strict ? .fail : .warn,
                "xcode-select keeps internal tools available",
                detail: selected
            )
        } catch {
            return DoctorCheck(.fail, "xcode-select reports selected developer directory", detail: error.localizedDescription)
        }
    }

    private func appleToolCheck(executable: String, arguments: [String], developer: String, label: String) -> DoctorCheck {
        do {
            let environment = appleToolEnvironment.merging(["DEVELOPER_DIR": developer]) { $1 }
            let result = try runner.run(executable, arguments: arguments, environment: environment)
            if result.succeeded {
                return DoctorCheck(.pass, label)
            }
            return DoctorCheck(.fail, label, detail: commandDetail(result))
        } catch {
            return DoctorCheck(.fail, label, detail: error.localizedDescription)
        }
    }

    private func simctlRuntimeCheck(profiles: [String], developer: String) -> DoctorCheck {
        do {
            let environment = appleToolEnvironment.merging(["DEVELOPER_DIR": developer]) { $1 }
            let result = try runner.run("/usr/bin/xcrun", arguments: ["simctl"] + profiles + ["list", "runtimes"], environment: environment)
            guard result.succeeded else {
                return DoctorCheck(.fail, "simctl runtimes responds", detail: commandDetail(result))
            }
            if result.stdout.contains("com.apple.CoreSimulator.SimRuntime") {
                return DoctorCheck(.pass, "simctl runtimes has available runtimes")
            }
            return DoctorCheck(.fail, "simctl runtimes has available runtimes", detail: result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return DoctorCheck(.fail, "simctl runtimes responds", detail: error.localizedDescription)
        }
    }

    private func launchctlSetenvCommand(directory: String) -> [String] {
        if geteuid() == 0,
           let sudoUser = environment["SUDO_USER"],
           !sudoUser.isEmpty,
           let uid = userID(for: sudoUser) {
            return ["/bin/launchctl", "asuser", uid, "/bin/launchctl", "setenv", "XCODES_DIRECTORY", directory]
        }
        return ["/bin/launchctl", "setenv", "XCODES_DIRECTORY", directory]
    }

    private func userID(for user: String) -> String? {
        guard let result = try? runner.run("/usr/bin/id", arguments: ["-u", user], environment: [:]),
              result.succeeded else {
            return nil
        }
        let uid = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return uid.isEmpty ? nil : uid
    }

    private func runOrThrow(_ command: [String]) throws {
        guard let executable = command.first else {
            throw CommandError("empty command")
        }
        let result = try runner.run(executable, arguments: Array(command.dropFirst()), environment: [:])
        guard result.succeeded else {
            let detail = commandDetail(result)
            throw CommandError(detail.isEmpty ? "command failed: \(command.joined(separator: " "))" : detail)
        }
    }

    func findExecutable(_ name: String) -> String? {
        guard let path = environment["PATH"] else {
            return nil
        }
        for directory in path.split(separator: ":", omittingEmptySubsequences: true).map(String.init) {
            let executable = "\(directory)/\(name)"
            if fileManager.isExecutableFile(atPath: executable) {
                return executable
            }
        }
        return nil
    }

    private func commandDetail(_ result: ProcessResult) -> String {
        [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private var appleToolEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    }
}
