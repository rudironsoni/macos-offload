import Darwin
import Foundation

/// What a wrapper does for one command. Decided first, as plain data, then carried out.
public enum WrapperPlan: Equatable, Sendable {
    /// Replace this process with the real tool. `environment` is added to the current one.
    case exec(executable: String, arguments: [String], environment: [String: String], warning: String?)
    /// Do not start the tool: print the message to stderr and exit with the code.
    case refuse(message: String, exitCode: Int32)
}

public struct WrapperRunner {
    public static let bypassVariable = "MACOS_OFFLOAD_SHIM_BYPASS"
    /// The process id that started `xcrun simctl`. xcrun keeps its id when it runs the tool, so
    /// only the same process coming back here is a loop. Children inherit it without effect.
    static let simctlVariable = "MACOS_OFFLOAD_SIMCTL_PID"

    private let runner: CommandRunning
    private let fileManager: FileManager

    public init(runner: CommandRunning = SystemCommandRunner(), fileManager: FileManager = .default) {
        self.runner = runner
        self.fileManager = fileManager
    }

    /// Runs one wrapped command. `XCODE_SHIM_DRY_RUN=1` prints an xcodebuild command instead.
    public func run(_ kind: WrapperKind, arguments: [String], config: StorageConfig) throws -> Never {
        switch kind {
        case .xcrun: try runXcrun(arguments: arguments, config: config)
        case .simctl: try runSimctl(arguments: arguments, config: config)
        case .xcodebuild:
            let dryRun = ProcessInfo.processInfo.environment["XCODE_SHIM_DRY_RUN"] == "1"
            try runXcodebuild(arguments: arguments, config: config, dryRun: dryRun)
        }
    }

    public func runXcrun(arguments: [String], config: StorageConfig) throws -> Never {
        try perform(plan(.xcrun, arguments: arguments, config: config))
    }

    /// Runs the real simctl in place of this process, like xcrun: its input, signals, live
    /// output and exit code are its own. Nothing is buffered and there is no time limit.
    public func runSimctl(arguments: [String], config: StorageConfig) throws -> Never {
        let environment = ProcessInfo.processInfo.environment
        if environment[Self.simctlVariable] == String(getpid()) {
            try perform(.refuse(message: Self.noSimctl(environment: environment), exitCode: 72))
        }
        try perform(plan(.simctl, arguments: arguments, config: config))
    }

    public func runXcodebuild(arguments: [String], config: StorageConfig, dryRun: Bool) throws -> Never {
        let plan = plan(.xcodebuild, arguments: arguments, config: config, dryRun: dryRun)
        if dryRun, case .exec(let executable, let arguments, let environment, let warning) = plan {
            if let warning {
                FileHandle.standardError.write(Data("\(warning)\n".utf8))
            }
            let settings = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.shellQuoted)" }
            print((settings + ([executable] + arguments).map(\.shellQuoted)).joined(separator: " "))
            throw ExitRequested(code: 0)
        }
        try perform(plan)
    }

    /// With `dryRun` the disk is only looked at: nothing is mounted, written or locked.
    public func plan(_ kind: WrapperKind, arguments: [String], config: StorageConfig, dryRun: Bool = false) -> WrapperPlan {
        // Shims can outlive an uninstall. With nothing installed and the disk away there is
        // no storage to protect, so the real tool runs as if the shim were not there. A journal
        // means that an install or uninstall stopped halfway, and its folders need protection.
        if case .success(nil) = Result(catching: { try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) }),
           !fileManager.fileExists(atPath: config.root),
           (try? MountOperation.requireClear(config)) != nil {
            return Self.untouched(kind, arguments: arguments)
        }
        let selection = Result { try ManagedMounts.installed(config: config, fileManager: fileManager) }
        return Self.plan(
            kind,
            arguments: arguments,
            config: config,
            environment: ProcessInfo.processInfo.environment,
            mounts: (try? selection.get()) ?? ManagedMounts.catalogue(config: config),
            customDerivedData: { customDerivedData(arguments, config: config) },
            customArchives: { customArchives(arguments, config: config) },
            missingXcode: { Self.missingXcode(environment: ProcessInfo.processInfo.environment) },
            selectedXcode: { Self.selectedXcode(environment: ProcessInfo.processInfo.environment) },
            managedXcodes: { managedXcodes($0, state: MountStateFactory.matching(runner)) }
        ) {
            _ = try selection.get()
            return try dryRun ? lookAtEnvironment(config: config) : prepareEnvironment(config: config)
        }
    }

    private static func untouched(_ kind: WrapperKind, arguments: [String]) -> WrapperPlan {
        .exec(executable: kind == .xcodebuild ? "/usr/bin/xcodebuild" : "/usr/bin/xcrun",
              arguments: kind == .simctl ? ["simctl"] + arguments : arguments, environment: [:], warning: nil)
    }

    /// `prepare` makes the disk ready (mounts, temporary folder) and throws when it cannot. It
    /// returns the configuration with the root where the volume is mounted right now.
    /// It is called only for commands that use the disk.
    /// `customDerivedData` and `customArchives` are asked only when the disk is not ready, `missingXcode` only when an
    /// install has the Xcode apps on the disk and the command does not need the disk.
    /// `selectedXcode` is asked when the command needs an Xcode. Nil is not known.
    /// `managedXcodes` only looks. Without another Xcode the only one there serves this command.
    public static func plan(
        _ kind: WrapperKind,
        arguments: [String],
        config: StorageConfig,
        environment: [String: String],
        mounts: [ManagedMount]? = nil,
        customDerivedData: () -> String? = { nil },
        customArchives: () -> String? = { nil },
        missingXcode: () -> String? = { nil },
        selectedXcode: () -> String? = { nil },
        managedXcodes: (StorageConfig) -> [String] = { _ in [] },
        applications: String = "/Applications",
        prepare: () throws -> StorageConfig
    ) -> WrapperPlan {
        let executable = kind == .xcodebuild ? "/usr/bin/xcodebuild" : "/usr/bin/xcrun"
        let toolArguments = kind == .simctl ? ["simctl"] + arguments : arguments
        let untouched = untouched(kind, arguments: arguments)

        if environment[bypassVariable] == "1" {
            return untouched
        }

        var need: ShimNeed
        switch kind {
        case .xcrun:
            need = ShimPolicy.xcrun(arguments, config: config, mounts: mounts)
        case .simctl:
            need = ShimPolicy.simctl(arguments, config: config, mounts: mounts)
        case .xcodebuild:
            need = ShimPolicy.xcodebuild(arguments, config: config, mounts: mounts)
        }
        let managed = mounts ?? []
        let tool = ShimPolicy.toolName(kind, arguments: arguments)
        let simctlIndex = kind == .simctl ? 0 : (ShimPolicy.xcrunToolIndex(arguments) ?? 0)
        let usesXcodeApps = managed.contains { $0.id == "xcode-apps" }
        let isOpen = (environment["DEVELOPER_DIR"] ?? "").isEmpty && ShimPolicy.needsXcode(kind, arguments)
        let selected = isOpen || usesXcodeApps ? selectedXcode() : nil
        let inUse = isOpen ? LocalXcode.inUse(selected, applications: applications) : selected
        let hasNoXcode = isOpen && inUse.map(LocalXcode.isTools) != false
        // xcrun stops at a selected folder that is gone, so it needs the name of the other one.
        let instead = isOpen && selected != nil && inUse != selected ? inUse : nil
        let local: [String: String] = instead.map { ["DEVELOPER_DIR": $0] } ?? [:]
        let needsXcode = tool == "xcodebuild" && need != .passThrough && usesXcodeApps
            && (hasNoXcode || !isOnThisMac(inUse, config: config))
        if needsXcode { need = .requiresStorage }
        guard need != .passThrough else {
            let found = hasNoXcode ? managedXcodes(config) : []
            if found.count == 1 {
                return .exec(executable: executable, arguments: toolArguments, environment: developerDir(found[0]), warning: nil)
            }
            if found.count > 1 {
                guard tool == "xcrun" else { return severalXcodes(found, tool: tool, kind, arguments, config) }
                let names = found.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                return .exec(executable: executable, arguments: toolArguments, environment: [:],
                             warning: "macos-offload: several Xcodes are on the external disk (\(names)). To use one: macos-offload xcodes run APP -- xcrun ...")
            }
            let line = usesXcodeApps && instead == nil ? missingXcode() : nil
            return .exec(executable: executable, arguments: toolArguments, environment: local, warning: line)
        }

        // Where the arguments of xcodebuild begin: at the start, or after "xcrun ... xcodebuild".
        let xcodebuildStart: Int? = tool != "xcodebuild" ? nil
            : kind == .xcodebuild ? 0 : ShimPolicy.xcrunToolIndex(arguments).map { $0 + 1 }
        let xcodebuildArguments = xcodebuildStart.map { Array(arguments[$0...]) }

        // xcodebuild holds its output back when it is piped. Keep it live, as before, unless
        // the user decided otherwise.
        var added: [String: String] = [:]
        if xcodebuildArguments != nil, environment["NSUnbufferedIO"] == nil {
            added["NSUnbufferedIO"] = "YES"
        }

        // Preparing the disk can mount the image with the selected Xcode, also when it then fails.
        func hasSelected() -> Bool { isOpen && selected.map { FileManager.default.fileExists(atPath: $0) } == true }
        let ready: StorageConfig
        do {
            ready = try prepare()
            if !hasSelected() { added.merge(local) { $1 } }
        } catch {
            if !hasSelected() { added.merge(local) { $1 } }
            let message = (error as? CommandError)?.message ?? error.localizedDescription
            let reason = message.split(separator: "\n").first.map(String.init) ?? "unknown"
            var custom: String?
            var archives: String?
            if let words = xcodebuildArguments, !needsXcode {
                if ShimPolicy.value(of: "-derivedDataPath", in: words) == nil { custom = customDerivedData() }
                if ShimPolicy.usesArchivesFolder(words) { archives = customArchives() }
                need = ShimPolicy.xcodebuild(words, config: config, mounts: mounts, derivedData: custom, archives: archives)
            }
            let hint = xcodebuildArguments.flatMap {
                ShimPolicy.simulatorHint($0, config: config, mounts: mounts ?? ManagedMounts.user(config: config))
            }
            if need == .prefersStorage {
                return .exec(
                    executable: executable,
                    arguments: toolArguments,
                    environment: added,
                    warning: "macos-offload: warning: the external disk is not ready (\(reason)); running \(tool) without it" + (hint.map { ". \($0)" } ?? "")
                )
            }
            // Only a missing disk is a missing disk. A lock that is held, a damaged
            // configuration or a full volume keep their own exit code and get other advice.
            let diskIsAway = message.hasPrefix(MountActions.rootUnavailable)
            if needsXcode, diskIsAway {
                return .refuse(message: xcodeRefusal(tool: tool, reason: reason, selected: selected, environment: environment, applications: applications), exitCode: 69)
            }
            return .refuse(
                message: refusal(
                    tool: tool,
                    reason: reason,
                    diskIsAway: diskIsAway,
                    blocker: xcodebuildArguments.flatMap { ShimPolicy.xcodebuildBlocker($0, config: config, mounts: mounts, derivedData: custom, archives: archives) },
                    hint: hint
                ),
                exitCode: diskIsAway ? 69 : (error as? CommandError)?.exitCode ?? 70
            )
        }

        // Only now is the image of the Xcode apps mounted.
        let isMissing = hasNoXcode && (!hasSelected() || selected.map(LocalXcode.isTools) == true)
        let found = isMissing ? managedXcodes(ready) : []
        if found.count > 1 { return severalXcodes(found, tool: tool, kind, arguments, config) }
        if found.count == 1 { added.merge(developerDir(found[0])) { $1 } }

        var finalArguments = toolArguments
        if tool == "simctl", managed.contains(where: \.readOnlyRuntime),
           ShimPolicy.simctlOptions(Array(toolArguments.dropFirst(simctlIndex + 1))).profiles == nil {
            finalArguments.insert(contentsOf: managed.profileArguments(ready), at: simctlIndex + 1)
        }
        if let xcodebuildStart, let xcodebuildArguments, ShimPolicy.xcodebuildLoadsProject(xcodebuildArguments) {
            finalArguments = Array(arguments[..<xcodebuildStart])
                + XcodebuildArguments.withSharedPackageCache(xcodebuildArguments, config: ready)
        }
        if usesDefaultTemporaryFolder(environment, config: config) {
            added["TMPDIR"] = ready.tmp.hasSuffix("/") ? ready.tmp : "\(ready.tmp)/"
        }
        return .exec(executable: executable, arguments: finalArguments, environment: added, warning: nil)
    }

    private static func developerDir(_ app: String) -> [String: String] { ["DEVELOPER_DIR": app + "/Contents/Developer"] }

    private static func severalXcodes(_ apps: [String], tool: String, _ kind: WrapperKind, _ arguments: [String], _ config: StorageConfig) -> WrapperPlan {
        let start: [String]
        switch kind {
        case .xcodebuild: start = ["xcodebuild"]
        case .simctl: start = ["xcrun", "simctl"]
        case .xcrun: start = ["xcrun"]
        }
        let words = (start + arguments).map(\.shellQuoted).joined(separator: " ")
        let lines = apps.map { app in
            "  " + XcodesCompatibilityActions.runCommand((app as NSString).lastPathComponent, config) + words
        }
        return .refuse(message: """
        macos-offload: \(tool) was not started.
        No Xcode on this Mac is selected, and several are on the external disk. Choose one for this command:
        \(lines.joined(separator: "\n"))
        """, exitCode: 72)
    }

    /// The Xcodes that this install keeps on the disk, while the right disk is there. Changes
    /// nothing. Runs only before a command that the Command Line Tools cannot do.
    func managedXcodes(_ config: StorageConfig, state: any MountStateReading) -> [String] {
        guard let saved = (try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)).flatMap({ $0 }),
              let uuid = try? URL(fileURLWithPath: config.root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              uuid.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame,
              let directory = try? config.appsDirectory() else { return [] }
        if directory == config.appMount {
            let actions = MountActions(runner: runner, fileManager: fileManager, state: state)
            let mounts = Components.mounts(ids: ["xcode-apps"], config: config)
            guard (try? actions.verifiedMountedIDs(mounts: mounts)) != nil else { return [] }
        }
        return LocalXcode.find(in: directory)
    }

    private static func isOnThisMac(_ folder: String?, config: StorageConfig) -> Bool {
        guard let folder, FileManager.default.fileExists(atPath: folder) else { return false }
        return ![config.root, config.appMount].contains { PathMatching.isDescendant(folder, of: $0) }
    }

    /// The active developer folder, found without starting a process.
    static func selectedXcode(environment: [String: String], links: [String] = XcodePlaces().links) -> String? {
        if let folder = environment["DEVELOPER_DIR"], !folder.isEmpty { return folder }
        return links.lazy.compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: $0) }.first
    }

    private static func xcodeRefusal(tool: String, reason: String, selected: String?, environment: [String: String],
                                     applications: String) -> String {
        let xcode = "For xcodebuild select an Xcode that is on this Mac" + LocalXcode.selectLine(in: applications)
        if selected.map(LocalXcode.isTools) == true {
            return """
            macos-offload: \(tool) was not started.
            Reason: \(reason)
            The Xcode apps of this install are on the external disk, and the selected Command Line Tools have no xcodebuild.
            Connect the disk and run the command again. \(xcode)
            """
        }
        let fromVariable = environment["DEVELOPER_DIR"].map { !$0.isEmpty } ?? false
        return """
        macos-offload: \(tool) was not started.
        Reason: \(reason)
        The Xcode apps of this install are on the external disk\(selected.map { ", and the selected Xcode is not on this Mac: \($0)" } ?? "").
        Connect the disk and run the command again. Until then you can select something on this Mac:\(fromVariable ? "\n  unset DEVELOPER_DIR" : "")
          \(XcodesCompatibilityActions.recovery)
        This brings back git and the compilers, but has no xcodebuild. \(xcode)
        """
    }

    /// False when the user chose a folder. The one of macOS is /var/folders/xx/yyyy/T.
    private static func usesDefaultTemporaryFolder(_ environment: [String: String], config: StorageConfig) -> Bool {
        guard let folder = environment["TMPDIR"], !folder.isEmpty else { return true }
        let parts = folder.split(separator: "/")
        let system = parts.first == "private" ? parts.dropFirst() : parts[...]
        return PathMatching.same(folder, config.tmp)
            || system.count == 5 && system.starts(with: ["var", "folders"]) && system.last == "T"
    }

    func customDerivedData(_ arguments: [String], config: StorageConfig) -> String? {
        customFolder("IDECustomDerivedDataLocation", arguments, config: config)
    }

    func customArchives(_ arguments: [String], config: StorageConfig) -> String? {
        customFolder("IDECustomDistributionArchivesLocation", arguments, config: config)
    }

    /// A folder that is set in Xcode. A relative one starts beside the project.
    private func customFolder(_ key: String, _ arguments: [String], config: StorageConfig) -> String? {
        guard PathMatching.same(config.home, NSHomeDirectory()),
              let result = try? runner.run("/usr/bin/defaults", arguments: ["read", "com.apple.dt.Xcode", key], environment: [:]),
              result.succeeded else { return nil }
        let folder = (result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard !folder.isEmpty, !folder.hasPrefix("/") else { return folder.isEmpty ? nil : folder }
        let project = ShimPolicy.value(of: "-workspace", in: arguments) ?? ShimPolicy.value(of: "-project", in: arguments)
        let here = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        let place = project.map { URL(fileURLWithPath: $0, relativeTo: here).deletingLastPathComponent() } ?? here
        return place.appendingPathComponent(folder).standardizedFileURL.path
    }

    /// One line about an active Xcode that is not there, with the way out. Starts no process,
    /// because this comes before every compiler call.
    static func missingXcode(environment: [String: String], links: [String] = XcodePlaces().links) -> String? {
        let manager = FileManager.default
        if let folder = environment["DEVELOPER_DIR"], !folder.isEmpty {
            return manager.fileExists(atPath: folder) ? nil
                : "macos-offload: DEVELOPER_DIR is not there: \(folder). Connect the external disk or run: unset DEVELOPER_DIR"
        }
        guard let folder = selectedXcode(environment: [:], links: links), !manager.fileExists(atPath: folder) else { return nil }
        return "macos-offload: the selected Xcode is not there: \(folder). Connect the external disk or run: "
            + XcodesCompatibilityActions.recovery
    }

    /// Without a simctl in the selected developer folder xcrun takes the one on PATH, which is
    /// the wrapper. The first line is what xcrun says when there is none.
    static func noSimctl(environment: [String: String], applications: String = "/Applications") -> String {
        let folder = environment["DEVELOPER_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        return """
        xcrun: error: unable to find utility "simctl", not a developer tool or in PATH
        macos-offload: simctl comes with Xcode, and \(folder.map { "DEVELOPER_DIR is \($0)" } ?? "the selected developer folder has none").
        \(folder == nil ? "Select" : "Run unset DEVELOPER_DIR. If that is not enough, select") an Xcode\(LocalXcode.selectLine(in: applications))
        If your Xcode is on the external disk, connect the disk first.
        """
    }

    /// Says what Xcode would have said less clearly.
    static func refusal(tool: String, reason: String, diskIsAway: Bool = true, blocker: XcodebuildBlocker? = nil, hint: String? = nil) -> String {
        let explanation: String
        if !diskIsAway {
            explanation = """
            The storage on the external disk could not be made ready, so \(tool) would fail or write to the wrong place.
            To see what is wrong: macos-offload mounts status
            To fix it: macos-offload mounts repair
            """
        } else if tool == "simctl" {
            explanation = """
            The simulators are stored on the external disk. Without it simctl prints an empty list, \
            or fails with errors such as "Invalid device" or "Unable to boot device".
            Connect the disk and run the command again.
            """
        } else if blocker == .simulator {
            explanation = """
            This command uses a simulator, and the simulators are stored on the external disk. \
            Without it Xcode finds no simulator to run on.
            Connect the disk and run the command again.
            """
        } else {
            let archive = blocker == .archive
                ? "\nAn archive also needs its own place: add -archivePath /path/on/this/Mac/App.xcarchive"
                : ""
            explanation = """
            This build keeps DerivedData and archives on the external disk. Without it Xcode fails with \
            errors such as "Permission denied", "unable to create directory" or "Could not write to build database".
            Connect the disk and run the command again, or keep this build on the Mac with:
              xcodebuild -derivedDataPath /path/on/this/Mac ...\(archive)
            """
        }
        return """
        macos-offload: \(tool) was not started.
        Reason: \(reason)
        \(explanation)\(hint.map { "\n\($0)." } ?? "")
        To run the real tool anyway: \(bypassVariable)=1 \(tool) ...
        """
    }

    private func perform(_ plan: WrapperPlan) throws -> Never {
        switch plan {
        case .refuse(let message, let exitCode):
            FileHandle.standardError.write(Data("\(message)\n".utf8))
            throw ExitRequested(code: exitCode)
        case .exec(let executable, let arguments, let environment, let warning):
            if let warning {
                FileHandle.standardError.write(Data("\(warning)\n".utf8))
            }
            var environment = environment
            if executable == "/usr/bin/xcrun", ShimPolicy.toolName(.xcrun, arguments: arguments) == "simctl" {
                environment[Self.simctlVariable] = String(getpid())
            }
            try exec(executable, arguments: arguments, environment: environment)
        }
    }

    private func prepareEnvironment(config: StorageConfig) throws -> StorageConfig {
        let actions = MountActions(runner: runner, fileManager: fileManager)
        try actions.reconcileInstalled(config: config)
        let ready = (try? actions.quickConfig(config)) ?? actions.effectiveConfig(config)
        guard fileManager.fileExists(atPath: ready.root) else {
            throw CommandError("\(MountActions.rootUnavailable): \(config.root)", exitCode: 69)
        }
        try fileManager.createDirectory(atPath: ready.tmp, withIntermediateDirectories: true)
        return ready
    }

    /// What `prepareEnvironment` would find, without doing anything: for a dry run.
    private func lookAtEnvironment(config: StorageConfig) throws -> StorageConfig {
        let ready = MountActions(runner: runner, fileManager: fileManager).effectiveConfig(config)
        guard fileManager.fileExists(atPath: ready.root) else {
            throw CommandError("\(MountActions.rootUnavailable): \(ready.root)", exitCode: 69)
        }
        return ready
    }

    func exec(_ executable: String, arguments: [String], environment: [String: String], removing: [String] = []) throws -> Never {
        var env = ProcessInfo.processInfo.environment
        for key in removing { env[key] = nil }
        for (key, value) in environment {
            env[key] = value
        }

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { key, value in
            strdup("\(key)=\(value)")
        }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        execve(executable, argv + [nil], envp + [nil])
        if errno == ENOEXEC, let shell = strdup("/bin/sh") {
            // A script without "#!". Every shell runs it this way.
            defer { free(shell) }
            execve(shell, [shell] + argv + [nil], envp + [nil])
        }
        throw CommandError("exec failed for \(executable): \(String(cString: strerror(errno)))")
    }
}

/// Where macOS keeps its selection and the apps. Tests use folders of their own.
struct XcodePlaces: Sendable {
    /// macOS asks them in this order.
    var links = ["/var/select/developer_dir", "/var/db/xcode_select_link"]
    var applications = "/Applications"
}

/// What this Mac has without the external disk.
enum LocalXcode {
    static let tools = "/Library/Developer/CommandLineTools"

    static func isTools(_ folder: String) -> Bool { PathMatching.same(folder, tools) }

    /// The Xcode apps in a folder. A link can lead to the disk, and Xcodes.app is another program.
    static func find(in folder: String) -> [String] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
        return names.filter { $0.hasSuffix(".app") && !$0.hasPrefix(".") }.map { folder + "/" + $0 }.filter { app in
            guard let node = (try? StorageTransfer.info(app)).flatMap({ $0 }), node.st_mode & S_IFMT == S_IFDIR else { return false }
            return FileManager.default.fileExists(atPath: app + "/Contents/Developer")
        }
    }

    /// The selected folder, or Xcode.app on this Mac when nothing is selected or the selection
    /// is gone. Nil when neither is there.
    static func inUse(_ selected: String?, applications: String) -> String? {
        let folders: [String?] = [selected, applications + "/Xcode.app/Contents/Developer"]
        return folders.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// Why a command of this tool did not start. For callers of `developerFolder` that get nil.
    static let notFound = CommandError("No Xcode is on this Mac or ready on the SSD, and simctl and xcodebuild come with it. "
        + "Connect the SSD or install an Xcode, then run the command again.", exitCode: 72)

    /// The developer folder for the simctl and xcodebuild commands that this tool starts itself.
    /// With the Command Line Tools selected, the state that this tool recommends, a plain
    /// `xcrun simctl` fails although an Xcode is there.
    ///
    /// Pass it as DEVELOPER_DIR to these two commands only, never to git or a compiler. The
    /// selection of the Mac does not change. The order is that of macOS: DEVELOPER_DIR, the
    /// selection, Xcode.app, then the newest other Xcode on this Mac. The last one is an Xcode of
    /// this install, and only while the disk has the saved UUID and the image of the apps is mounted.
    ///
    /// Nil without an Xcode: print one line, such as `notFound`, and do not start the command.
    /// The folder can be on the SSD, so ask again after a reconnect and never keep it. An eject
    /// has to end what it starts from there before it detaches anything.
    /// Starts no process while this Mac has an Xcode.
    static func developerFolder(config: StorageConfig, runner: CommandRunning,
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                places: XcodePlaces = XcodePlaces()) -> String? {
        var first: [String] = places.links.compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: $0) }
        if let folder = environment["DEVELOPER_DIR"], !folder.isEmpty { first.insert(folder, at: 0) }
        first.append(places.applications + "/Xcode.app")
        if let folder = first.lazy.compactMap(withSimctl).first { return folder }
        let local = find(in: places.applications).filter { ($0 as NSString).lastPathComponent.hasPrefix("Xcode") }
        if let folder = newestFirst(local).lazy.compactMap(withSimctl).first { return folder }
        let current = MountActions(runner: runner).effectiveConfig(config)
        let managed = WrapperRunner(runner: runner).managedXcodes(current, state: MountStateFactory.matching(runner))
        return newestFirst(managed).lazy.compactMap(withSimctl).first
    }

    /// Goes in front of a printed simctl or xcodebuild command, so that it runs as it is. Empty
    /// when macOS finds the same Xcode by itself.
    static func commandPrefix(config: StorageConfig, runner: CommandRunning, environment: [String: String], places: XcodePlaces) -> String {
        guard let folder = developerFolder(config: config, runner: runner, environment: environment, places: places) else { return "" }
        let selected = WrapperRunner.selectedXcode(environment: environment, links: places.links) ?? places.applications + "/Xcode.app"
        return withSimctl(selected) == folder ? "" : "DEVELOPER_DIR=\(folder.shellQuoted) "
    }

    /// Apple takes the app as well as the folder in it.
    private static func withSimctl(_ path: String) -> String? {
        [path, path + "/Contents/Developer"].first { FileManager.default.isExecutableFile(atPath: $0 + "/usr/bin/simctl") }
    }

    private static func newestFirst(_ apps: [String]) -> [String] {
        func version(_ app: String) -> String {
            let info = NSDictionary(contentsOfFile: app + "/Contents/Info.plist")
            return info?["CFBundleShortVersionString"] as? String ?? ""
        }
        let known = apps.map { (app: $0, version: version($0)) }
        return known.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }.map(\.app)
    }

    /// Goes behind "Select an Xcode".
    static func selectLine(in applications: String) -> String {
        guard let app = find(in: applications).first(where: { ($0 as NSString).lastPathComponent.hasPrefix("Xcode") }) else {
            return ", for example: sudo xcode-select -s /Applications/Xcode.app"
        }
        return ": sudo xcode-select -s " + app.shellQuoted
    }
}

/// This tool, started as `xcrun`, `simctl` or `xcodebuild` through a link.
public struct WrapperCall {
    let kind: WrapperKind
    let home: String

    /// Nil when this process has another name.
    public init?() {
        guard let path = LauncherCall.startedPath() else { return nil }
        self.init(path: path)
    }

    init?(path: String) {
        let name = (path as NSString).lastPathComponent
        let kinds: [String: WrapperKind] = ["xcrun": .xcrun, "simctl": .simctl, "xcodebuild": .xcodebuild]
        guard let kind = kinds[name] else { return nil }
        let ending = "/.local/bin/" + name
        self.kind = kind
        home = path.hasSuffix(ending) ? String(path.dropLast(ending.count)) : NSHomeDirectory()
    }

    public func run(_ arguments: [String]) throws -> Never {
        let place = StorageConfig(root: Self.noRoot, home: home)
        let saved = try? MountLifecycleFiles.loadConfiguration(config: place, fileManager: .default)
        try WrapperRunner().run(kind, arguments: arguments, config: saved.map { place.replacingRoot($0.rootPath) } ?? place)
    }

    /// Never exists and holds nothing. Without an install the real tool then runs as typed, and
    /// an unfinished operation or a damaged record still stops what needs the disk.
    private static let noRoot = "/dev/null/no-storage"
}

extension MountActions {
    /// `resolvedConfig` without the time that diskutil needs, when the saved root is on the
    /// volume with the saved UUID. Anything else gets the full check.
    func quickConfig(_ config: StorageConfig) throws -> StorageConfig {
        if let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
           try isSavedRoot(config, saved) { return withEarlierRoots(config, volumeUUID: saved.volumeUUID) }
        return try resolvedConfig(config)
    }
}

public struct ExitRequested: Error, Equatable {
    public let code: Int32

    public init(code: Int32) {
        self.code = code
    }
}

public enum XcodebuildArguments {
    /// The only thing the wrapper still adds: one package checkout folder on the disk, shared
    /// by all projects, for every command that loads a project, and only when the command
    /// does not name its own.
    /// Everything the user typed is kept, in order. Nothing else is forced: no
    /// -derivedDataPath, no SYMROOT or OBJROOT, no module cache paths.
    public static func withSharedPackageCache(_ arguments: [String], config: StorageConfig) -> [String] {
        guard !arguments.contains("-clonedSourcePackagesDirPath") else {
            return arguments
        }
        return ["-clonedSourcePackagesDirPath", config.packageCache] + arguments
    }
}
