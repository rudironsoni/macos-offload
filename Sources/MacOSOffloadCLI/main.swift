import Foundation
import Darwin
import MacOSOffloadCore

@main
enum Main {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        var log: OperationLog?
        do {
            if let wrapper = WrapperCall() { try wrapper.run(arguments) }
            if let launcher = LauncherCall() { try launcher.run(arguments) }
            log = OperationLog(arguments: arguments)
            try CLI(log: log).run(arguments)
            log?.finish(exitCode: 0)
        } catch let exit as ExitRequested {
            log?.finish(exitCode: exit.code)
            Foundation.exit(exit.code)
        } catch let error as CommandError {
            log?.finish(exitCode: error.exitCode, error: error.message)
            FileHandle.standardError.write(Data((error.message + "\n").utf8))
            Foundation.exit(error.exitCode)
        } catch {
            log?.finish(exitCode: 1, error: error.localizedDescription)
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            Foundation.exit(1)
        }
    }
}

struct CLI {
    let log: OperationLog?

    func run(_ rawArguments: [String]) throws {
        try KeepAwake.during(rawArguments) { try dispatch(rawArguments) }
    }

    private func dispatch(_ rawArguments: [String]) throws {
        var arguments = Arguments(rawArguments)
        let command = arguments.popCommand() ?? "help"

        if let topic = HelpTopic.requested(by: rawArguments) { return printHelp(topic) }
        switch command {
        case "help", "-h", "--help":
            printHelp()
        case "version", "--version":
            print(Version.current.displayString)
        case "doctor":
            try doctor(arguments: &arguments)
        case "setup":
            try setup(arguments: &arguments)
        case "repair":
            try repair(arguments: &arguments)
        case "init":
            try initialize(arguments: &arguments)
        case "mount":
            try mount(arguments: &arguments)
        case "unmount":
            try unmount(arguments: &arguments)
        case "install-shims":
            try installShims(arguments: &arguments)
        case "install-launchd":
            try installLaunchd(arguments: &arguments)
        case "uninstall-launchd":
            try uninstallLaunchd(arguments: &arguments)
        case "daemon":
            try daemon(arguments: &arguments)
        case "launchd":
            try launchd(arguments: &arguments)
        case "eject":
            try storageOperation("eject", arguments: &arguments)
        case "mounts":
            try mounts(arguments: &arguments)
        case "components":
            try components(arguments: &arguments)
        case "tools":
            try tools(arguments: &arguments)
        case "xcodes":
            try xcodes(arguments: &arguments)
        case "sim":
            try sim(arguments: &arguments)
        case "wrap-xcrun":
            try wrapper(arguments: arguments.remaining, kind: .xcrun)
        case "wrap-simctl":
            try wrapper(arguments: arguments.remaining, kind: .simctl)
        case "wrap-xcodebuild":
            try wrapper(arguments: arguments.remaining, kind: .xcodebuild)
        default:
            throw CommandError("unknown command: \(command)\n\nRun macos-offload help.", exitCode: 64)
        }
    }

    private func setup(arguments: inout Arguments) throws {
        var options = Setup.Options(toolPath: arguments.popOption("--tool-path") ?? defaultToolPath())
        options.dryRun = arguments.popFlag("--dry-run")
        options.yes = arguments.popFlag("--yes")
        options.load = !arguments.popFlag("--no-load")
        let choice = try ComponentRequest.parse(profile: nil, only: arguments.popOption("--add"), except: arguments.popOption("--except"))
        options.add = choice.only
        options.except = choice.except
        if arguments.popFlag("--clean-caches") { options.cleanCaches = true }
        if arguments.popFlag("--keep-caches") { options.cleanCaches = false }
        if arguments.popFlag("--shell") { options.shell = true }
        if arguments.popFlag("--no-shell") { options.shell = false }
        let root = arguments.popOption("--root")
        let home = arguments.popOption("--home") ?? NSHomeDirectory()
        try arguments.rejectUnknown()
        let terminal = isatty(STDIN_FILENO) == 1
        guard terminal || options.yes || options.dryRun else {
            throw CommandError("setup asks questions. Run it in a terminal, or add --yes, or preview with --dry-run.", exitCode: 64)
        }
        var setup = Setup(ask: { question in
            print(question, terminator: "")
            fflush(stdout)
            return readLine()
        }, say: { line in
            print(line)
            if line.hasPrefix("==> ") { log?.record([String(line.dropFirst(4))]) }
        })
        setup.reporter = reporter()
        setup.onStart = { log?.start() }
        let config = StorageConfig(root: try setup.chooseRoot(home: home, explicit: root, interactive: terminal && !options.yes), home: home)
        try setup.run(config: config, options: options)
    }

    private func doctor(arguments: inout Arguments) throws {
        let config = try makeConfig(arguments: &arguments)
        let json = arguments.popFlag("--json")
        let requireShims = arguments.popFlag("--require-shims")
        let skipSimctl = arguments.popFlag("--skip-simctl")
        let strict = arguments.popFlag("--strict")
        try arguments.rejectUnknown()

        let report = Doctor().run(config: config, requireShims: requireShims, validateSimctl: !skipSimctl, strict: strict)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report))
            print()
        } else {
            for check in report.checks {
                print(check.humanLine)
            }
            report.space?.lines.forEach { print($0) }
            report.usage?.lines.forEach { print($0) }
            report.runtimes?.lines.forEach { print($0) }

            if report.passed {
                print("OK xcode external storage doctor passed")
            } else if !report.isOffline {
                FileHandle.standardError.write(Data("FAIL xcode external storage doctor found \(report.failureCount) issue(s)\n".utf8))
            }
        }

        if !report.passed {
            throw ExitRequested(code: report.exitCode)
        }
    }

    private func repair(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let explicitShimDir = arguments.popOption("--shim-dir")
        let scope = try launchdScope(arguments.popOption("--scope") ?? "all")
        let dryRun = arguments.popFlag("--dry-run")
        let policy = try dataPolicy(&arguments)
        let load = arguments.popFlag("--load")
        let installShims = arguments.popFlag("--install-shims")
        let verbose = arguments.popFlag("--verbose")
        let request = try componentRequest(arguments: &arguments)
        let config = try makeConfig(arguments: &arguments, explicitShimDir: explicitShimDir)
        try arguments.rejectUnknown()

        log?.start()
        // A conflict must show before the copy, not after it.
        if installShims { _ = try StorageActions().installShims(config: config, toolPath: toolPath, dryRun: true) }
        let first = MountActions().installPlan(config: config, request: request, policy: policy)
        let plan = try transfer(first, home: config.home, dryRun: dryRun) { actions in
            try actions.install(
                config: config,
                toolPath: toolPath,
                scope: scope,
                load: load,
                dryRun: dryRun,
                components: request, localData: policy
            ) {
                guard installShims else { return [] }
                return try StorageActions().installShims(config: config, toolPath: toolPath, dryRun: dryRun)
            }
        }

        printActions(plan, verbose: verbose)
    }

    private func initialize(arguments: inout Arguments) throws {
        let config = try makeConfig(arguments: &arguments)
        let dryRun = arguments.popFlag("--dry-run")
        let createImages = !arguments.popFlag("--no-create-images")
        let verbose = arguments.popFlag("--verbose")
        try arguments.rejectUnknown()

        log?.start()
        let actions = try StorageActions().initialize(config: config, createImages: createImages, dryRun: dryRun)
        printActions(actions, verbose: verbose)
    }

    private func mount(arguments: inout Arguments) throws {
        let kind = try mountKind(arguments.popCommand())
        let config = try makeConfig(arguments: &arguments)
        let dryRun = arguments.popFlag("--dry-run")
        let verbose = arguments.popFlag("--verbose")
        try arguments.rejectUnknown()

        log?.start()
        let actions = try StorageActions().mount(kind, config: config, dryRun: dryRun)
        printActions(actions, verbose: verbose)
    }

    private func unmount(arguments: inout Arguments) throws {
        let kind = try mountKind(arguments.popCommand())
        let config = try makeConfig(arguments: &arguments)
        let dryRun = arguments.popFlag("--dry-run")
        let verbose = arguments.popFlag("--verbose")
        try arguments.rejectUnknown()

        log?.start()
        let actions = try StorageActions().unmount(kind, config: config, dryRun: dryRun)
        printActions(actions, verbose: verbose)
    }

    private func installShims(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let explicitShimDir = arguments.popOption("--shim-dir")
        let dryRun = arguments.popFlag("--dry-run")
        let verbose = arguments.popFlag("--verbose")
        let config = try makeConfig(arguments: &arguments, explicitShimDir: explicitShimDir)
        try arguments.rejectUnknown()

        let shims = StorageActions()
        log?.start()
        let actions = try shims.installShims(config: config, toolPath: toolPath, dryRun: dryRun) + shims.shimNotice(config: config, toolPath: toolPath)
        printActions(actions, verbose: verbose)
    }

    private func installLaunchd(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let scope = try launchdScope(arguments.popOption("--scope") ?? "all")
        let dryRun = arguments.popFlag("--dry-run")
        let load = arguments.popFlag("--load")
        let verbose = arguments.popFlag("--verbose")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        log?.start()
        let actions = try MountActions().install(
            config: config,
            toolPath: toolPath,
            scope: scope,
            load: load,
            dryRun: dryRun
        )
        printActions(actions, verbose: verbose)
    }

    private func uninstallLaunchd(arguments: inout Arguments) throws {
        let scope = try launchdScope(arguments.popOption("--scope") ?? "all")
        let dryRun = arguments.popFlag("--dry-run")
        let unload = arguments.popFlag("--unload")
        let onReboot = arguments.popFlag("--on-reboot")
        let verbose = arguments.popFlag("--verbose")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        log?.start()
        // Asked first, because the uninstall deletes the saved list.
        let left = scope == .system ? [] : MountActions().leftAfterUninstall(config: config)
        let actions = try MountActions().uninstall(
            config: config,
            scope: scope,
            unload: unload,
            onReboot: onReboot,
            dryRun: dryRun
        )
        // The advice about open terminals is the last line.
        let isAdvice = { (line: String) in line == MountActions.reopenTerminal }
        printActions(actions.filter { !isAdvice($0) }, verbose: verbose)
        left.forEach { print($0) }
        show(actions.filter(isAdvice))
    }

    private func daemon(arguments: inout Arguments) throws {
        let subcommand = arguments.popCommand() ?? "help"

        switch subcommand {
        case "install":
            try installSystemLaunchd(arguments: &arguments)
        case "help", "-h", "--help":
            printDaemonHelp()
        default:
            throw CommandError("unknown daemon command: \(subcommand)", exitCode: 64)
        }
    }

    private func launchd(arguments: inout Arguments) throws {
        let subcommand = arguments.popCommand() ?? "help"

        switch subcommand {
        case "install":
            try installSystemLaunchd(arguments: &arguments)
        case "help", "-h", "--help":
            printLaunchdHelp()
        default:
            throw CommandError("unknown launchd command: \(subcommand)", exitCode: 64)
        }
    }

    private func mounts(arguments: inout Arguments) throws {
        let subcommand = arguments.popCommand() ?? "help"

        switch subcommand {
        case "install":
            try mountsInstall(arguments: &arguments)
        case "repair":
            try mountsRepair(arguments: &arguments)
        case "uninstall":
            try mountsUninstall(arguments: &arguments)
        case "status":
            try mountsStatus(arguments: &arguments)
        case "restore", "recover", "eject":
            try storageOperation(subcommand, arguments: &arguments)
        case "agent":
            try mountsAgent(arguments: &arguments)
        case "verify":
            try mountsVerify(arguments: &arguments)
        case "compact":
            let only = try ComponentRequest.parse(profile: nil, only: arguments.popOption("--only"), except: nil).only
            let dryRun = arguments.popFlag("--dry-run")
            let detach = arguments.popFlag("--detach")
            let config = try makeConfig(arguments: &arguments)
            try arguments.rejectUnknown()
            log?.start()
            let reporter = reporter()
            defer { reporter.finish() }
            var actions = MountActions()
            actions.onStep = { reporter.step($0) }
            show(try actions.compact(config: config, only: only, dryRun: dryRun, detach: detach))
        case "flush":
            try mountsFlush(arguments: &arguments)
        case "reserve":
            try mountsReserve(arguments: &arguments)
        case "help", "-h", "--help":
            printMountsHelp()
        default:
            throw CommandError("unknown mounts command: \(subcommand)", exitCode: 64)
        }
    }

    private func dataPolicy(_ arguments: inout Arguments) throws -> LocalDataPolicy {
        let migrate = arguments.popFlag("--migrate")
        let backup = arguments.popFlag("--backup-only")
        guard !(migrate && backup) else { throw CommandError("choose --migrate or --backup-only", exitCode: 64) }
        return migrate ? .migrate : backup ? .backupOnly : .requireChoice
    }

    private func storageOperation(_ name: String, arguments: inout Arguments) throws {
        let dryRun = arguments.popFlag("--dry-run")
        let verbose = arguments.popFlag("--verbose")
        let sleep = name == "eject" && arguments.popFlag("--sleep")
        let unload = name == "restore" && arguments.popFlag("--unload")
        let leave = name == "restore" && arguments.popFlag("--leave-on-ssd")
        let only = name == "restore" ? arguments.popOption("--only") : nil
        let request = try ComponentRequest.parse(profile: nil, only: only, except: nil)
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()
        log?.start()
        var actions = MountActions()
        let plan: [String]
        switch name {
        case "restore":
            let first = actions.restorePlan(config: config, only: request.only, dryRun: dryRun)
            plan = try transfer(first, home: config.home, dryRun: dryRun, away: false) {
                try $0.restore(config: config, only: request.only, unload: unload, leaveOnSSD: leave, dryRun: dryRun)
            }
        case "recover": plan = try actions.recover(config: config, dryRun: dryRun)
        default:
            if let notice = XcodesCompatibilityActions().selectionNotice(config) { print(notice) }
            let reporter = reporter()
            defer { reporter.finish() }
            actions.onStep = { reporter.step($0) }
            plan = try actions.eject(config: config, dryRun: dryRun, sleep: sleep)
        }
        printActions(plan, verbose: verbose)
    }

    private func mountsInstall(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let scope = try launchdScope(arguments.popOption("--scope") ?? "all")
        let dryRun = arguments.popFlag("--dry-run")
        let policy = try dataPolicy(&arguments)
        let load = arguments.popFlag("--load")
        let verbose = arguments.popFlag("--verbose")
        let request = try componentRequest(arguments: &arguments)
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        log?.start()
        let first = MountActions().installPlan(config: config, request: request, policy: policy)
        let actions = try transfer(first, home: config.home, dryRun: dryRun) {
            try $0.install(
                config: config, toolPath: toolPath, scope: scope, load: load, dryRun: dryRun, components: request, localData: policy
            )
        }
        printActions(actions, verbose: verbose)
    }

    private func mountsRepair(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let scope = try launchdScope(arguments.popOption("--scope") ?? "all")
        let dryRun = arguments.popFlag("--dry-run")
        let policy = try dataPolicy(&arguments)
        let load = arguments.popFlag("--load")
        let verbose = arguments.popFlag("--verbose")
        let request = try componentRequest(arguments: &arguments)
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        log?.start()
        let first = MountActions().installPlan(config: config, request: request, policy: policy)
        let actions = try transfer(first, home: config.home, dryRun: dryRun) {
            try $0.repair(
                config: config, toolPath: toolPath, scope: scope, load: load, dryRun: dryRun, components: request, localData: policy
            )
        }
        printActions(actions, verbose: verbose)
    }

    private func mountsUninstall(arguments: inout Arguments) throws {
        let scopeValue = arguments.popOption("--scope")
        let dryRun = arguments.popFlag("--dry-run")
        let unload = arguments.popFlag("--unload")
        let onReboot = arguments.popFlag("--on-reboot")
        // System mounts are only left by old releases, and can only go at a restart.
        let scope = try launchdScope(scopeValue ?? (onReboot ? "all" : "user"))
        let verbose = arguments.popFlag("--verbose")
        let request = try componentRequest(arguments: &arguments)
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        if !request.isEmpty {
            // Single components: the agent and everything else stay as they are.
            guard !unload, !onReboot, scopeValue == nil || scope == .user else {
                throw CommandError("--only and --except remove single components; they do not go with --unload, --on-reboot or a system scope", exitCode: 64)
            }
            log?.start()
            printActions(try MountActions().uninstall(components: request, config: config, dryRun: dryRun), verbose: verbose)
            return
        }

        log?.start()
        // Asked first, because the uninstall deletes the saved list.
        let left = scope == .system ? [] : MountActions().leftAfterUninstall(config: config)
        let actions = try MountActions().uninstall(
            config: config,
            scope: scope,
            unload: unload,
            onReboot: onReboot,
            dryRun: dryRun
        )
        // The advice about open terminals is the last line.
        let isAdvice = { (line: String) in line == MountActions.reopenTerminal }
        printActions(actions.filter { !isAdvice($0) }, verbose: verbose)
        left.forEach { print($0) }
        show(actions.filter(isAdvice))
    }

    /// Lists what can be moved to the disk, and what this install has.
    private func components(arguments: inout Arguments) throws {
        let json = arguments.popFlag("--json")
        let explicitHome = arguments.popOption("--home")
        let root = arguments.popOption("--root")
        try arguments.rejectUnknown()
        // No disk is needed to print the list. With one the notes also know its files.
        let config = StorageConfig(root: root ?? "/Volumes/ExternalDisk", home: explicitHome ?? NSHomeDirectory())
        let statuses = try MountActions().componentStatuses(config: config)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(statuses))
            print()
            return
        }
        for status in statuses {
            print("\(status.id)  [\(status.tier.rawValue)]  \(status.installed ? "installed" : "not installed")")
            print("    \(status.title): \(status.mountPoints.joined(separator: ", "))")
            print("    Requires macOS \(status.minimumMacOS) or later\(status.supported ? "" : " (unsupported)")")
            print("    Disk unplugged: \(status.whenUnplugged)")
            print("    Data: \(status.dataNote)")
            if let note = status.note { print("    Note: \(note)") }
            let versions = status.testedMacOS.map(String.init).joined(separator: ", ")
            print("    \(versions.isEmpty ? "Not tested with a real disk" : "Tested with a real disk on macOS " + versions)")
        }
    }

    private func componentRequest(arguments: inout Arguments) throws -> ComponentRequest {
        try ComponentRequest.parse(
            profile: arguments.popOption("--profile"),
            only: arguments.popOption("--only"),
            except: arguments.popOption("--except")
        )
    }

    private func mountsFlush(arguments: inout Arguments) throws {
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        let outcomes = try MountFlusher().flush(config: MountActions().savingConfig(config))
        if outcomes.isEmpty {
            print("nothing to flush: no managed image is mounted")
            return
        }
        var failed = false
        for outcome in outcomes {
            if let error = outcome.error {
                failed = true
                FileHandle.standardError.write(Data("FAIL \(outcome.path): \(error)\n".utf8))
            } else {
                print("flushed \(outcome.path)")
            }
        }
        if failed {
            throw ExitRequested(code: 74)
        }
    }

    private func mountsReserve(arguments: inout Arguments) throws {
        let release = arguments.popFlag("--release")
        let restore = arguments.popFlag("--restore")
        let dryRun = arguments.popFlag("--dry-run")
        let sizeValue = arguments.popOption("--size-mb")
        let given = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()
        // Creating or deleting a file needs the same identity checks as a mount. Only showing
        // the free space does not.
        let config = (release || restore) && !dryRun
            ? try MountActions().resolvedConfig(given)
            : MountActions().effectiveConfig(given)
        guard !(release && restore) else {
            throw CommandError("use --release or --restore, not both", exitCode: 64)
        }
        let bytes = try SpaceReserve.bytes(fromMegabytes: sizeValue)
        guard sizeValue == nil || restore else {
            throw CommandError("--size-mb only applies to --restore", exitCode: 64)
        }

        let reserve = SpaceReserve()
        if release || restore { log?.start() }
        if release {
            show(try reserve.release(config: config, dryRun: dryRun))
        } else if restore {
            guard FileManager.default.fileExists(atPath: config.root) else {
                throw CommandError("configured external root is not available: \(config.root)", exitCode: 69)
            }
            let actions = try reserve.ensure(config: config, bytes: bytes, dryRun: dryRun)
            let inPlace = sizeValue == nil
                ? "the free-space reserve is already in place"
                : "the free-space reserve is already in place and keeps its size. To change it: mounts reserve --release, then --restore --size-mb N"
            show(actions.isEmpty ? [inPlace] : actions)
        }
        let check = reserve.check(config: config)
        print(check.humanLine)
        if check.status == .fail {
            throw ExitRequested(code: 1)
        }
    }

    private func mountsStatus(arguments: inout Arguments) throws {
        let scope = try launchdScope(arguments.popOption("--scope") ?? "all")
        let json = arguments.popFlag("--json")
        let verbose = arguments.popFlag("--verbose")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        let report = MountActions().status(config: config, scope: scope, detailed: verbose)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report))
            print()
        } else {
            MountStatusFormatter.messages(for: report).forEach { print($0) }
            if verbose {
                print()
                print("Checks:")
                report.checks.forEach { print("  \($0.humanLine)") }
                report.usage?.lines.forEach { print($0) }
            }
            if report.passed {
                print("OK macos-offload mounts status passed")
            } else if !report.isOffline {
                FileHandle.standardError.write(Data("FAIL macos-offload mounts status found \(report.failureCount) issue(s)\n".utf8))
            }
        }

        if !report.passed {
            throw ExitRequested(code: report.exitCode)
        }
    }

    private func mountsAgent(arguments: inout Arguments) throws {
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()
        try MountAgent().run(config: config)
    }

    private func mountsVerify(arguments: inout Arguments) throws {
        let modeValue = arguments.popOption("--mode") ?? "user"
        guard let mode = MountVerificationMode(rawValue: modeValue) else {
            throw CommandError("expected verification mode: user or e2e", exitCode: 64)
        }

        let environment = ProcessInfo.processInfo.environment
        let scratchRoot = arguments.popOption("--scratch-root")
            ?? environment["MACOS_OFFLOAD_VERIFY_ROOT"]
        guard let scratchRoot, !scratchRoot.isEmpty else {
            throw CommandError("missing scratch root. Pass --scratch-root PATH or set MACOS_OFFLOAD_VERIFY_ROOT.", exitCode: 64)
        }

        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let home = arguments.popOption("--home") ?? environment["MACOS_OFFLOAD_VERIFY_HOME"] ?? verificationHome(environment: environment)
        let runtime = arguments.popOption("--runtime") ?? environment["MACOS_OFFLOAD_VERIFY_RUNTIME"]
        let deviceType = arguments.popOption("--device-type") ?? environment["MACOS_OFFLOAD_VERIFY_DEVICE_TYPE"]
        let keepArtifacts = arguments.popFlag("--keep-artifacts")
            || environmentFlag(environment["MACOS_OFFLOAD_VERIFY_KEEP_ARTIFACTS"])
        let allowSystem = arguments.popFlag("--allow-system")
            || environmentFlag(environment["MACOS_OFFLOAD_VERIFY_ALLOW_SYSTEM"])
        let allowSimDelete = arguments.popFlag("--allow-sim-delete")
            || environmentFlag(environment["MACOS_OFFLOAD_VERIFY_ALLOW_SIM_DELETE"])
        let bootTimeout = Int(arguments.popOption("--boot-timeout") ?? "1800") ?? 1800
        try arguments.rejectUnknown()

        let options = MountVerificationOptions(
            mode: mode,
            scratchRoot: scratchRoot,
            home: home,
            toolPath: toolPath,
            runtime: runtime,
            deviceType: deviceType,
            keepArtifacts: keepArtifacts,
            allowSystem: allowSystem,
            allowSimDelete: allowSimDelete,
            bootTimeoutSeconds: bootTimeout
        )

        log?.start()
        try MountVerification().run(options: options) { event in
            print(event)
        }
    }

    private func tools(arguments: inout Arguments) throws {
        let action = arguments.popCommand()
        if action == "clean" {
            let dryRun = arguments.popFlag("--dry-run")
            let yes = arguments.popFlag("--yes")
            let config = try makeConfig(arguments: &arguments)
            try arguments.rejectUnknown()
            guard yes || dryRun || isatty(STDIN_FILENO) == 1 else {
                throw CommandError("tools clean asks before it deletes. Run it in a terminal, or add --yes, or preview with --dry-run.", exitCode: 64)
            }
            if yes { log?.start() }
            show(try MountActions().cleanToolCaches(config: config, dryRun: dryRun, confirm: yes ? nil : { lines in
                lines.forEach { print($0) }
                print("Delete them? [y/N] ", terminator: "")
                fflush(stdout)
                let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                let accepted = ["y", "yes"].contains(answer)
                if accepted { log?.start() } else { log?.cancel() }
                return accepted
            }))
            return
        }
        if action == "env" {
            let config = try makeConfig(arguments: &arguments)
            try arguments.rejectUnknown()
            let shell = MountActions().toolEnvironment(config: config)
            if let warning = shell.warning { FileHandle.standardError.write(Data("macos-offload: \(warning)\n".utf8)) }
            shell.lines.forEach { print($0) }
            return
        }
        guard let action, let id = arguments.popCommand() else {
            throw CommandError("expected tools env or tools run ID[,ID] -- COMMAND or tools adopt|import|export ID PATH", exitCode: 64)
        }
        let storage = MountActions()
        if action == "run" {
            let rest = arguments.remaining
            guard let index = rest.firstIndex(of: "--"), index + 1 < rest.count else {
                throw CommandError("expected -- COMMAND", exitCode: 64)
            }
            var options = Arguments(Array(rest[..<index]))
            let config = try makeConfig(arguments: &options)
            try options.rejectUnknown()
            try storage.runTools(id.components(separatedBy: ","), command: Array(rest.dropFirst(index + 1)),
                                 config: config, shim: false)
        }
        guard ["adopt","import","export"].contains(action), let path = arguments.popCommand(), !path.hasPrefix("-") else {
            throw CommandError("expected tools adopt|import|export ID PATH", exitCode: 64)
        }
        let dryRun = arguments.popFlag("--dry-run")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()
        log?.start()
        show([try storage.transferTool(id, action: action, path: path, config: config, dryRun: dryRun)])
    }

    private func xcodes(arguments: inout Arguments) throws {
        let subcommand = arguments.popCommand() ?? "help"

        switch subcommand {
        case "install", "runtime-download", "runtime-import", "adopt", "run":
            guard let value = arguments.popCommand(), !value.hasPrefix("-") else {
                throw CommandError("xcodes \(subcommand) requires a version or path", exitCode: 64)
            }
            var tool = XcodesCompatibilityActions()
            if subcommand == "run" {
                let rest = arguments.remaining
                guard let separator = rest.firstIndex(of: "--"), separator + 1 < rest.count else {
                    throw CommandError("expected -- COMMAND", exitCode: 64)
                }
                var options = Arguments(Array(rest[..<separator]))
                let config = try makeConfig(arguments: &options)
                try options.rejectUnknown()
                try tool.run(value, command: Array(rest.dropFirst(separator + 1)), config: config)
                return
            }
            let dry = arguments.popFlag("--dry-run")
            let config = try makeConfig(arguments: &arguments)
            try arguments.rejectUnknown()
            log?.start()
            if subcommand == "runtime-import" {
                let reporter = reporter()
                defer { reporter.finish() }
                tool.onStep = { reporter.step($0) }
                printActions(try tool.importRuntime(value, config: config, dryRun: dry), verbose: false)
            } else if subcommand == "adopt" {
                let plan = try tool.adopt(value, config: config, dryRun: dry) { path in
                    guard isatty(STDIN_FILENO) == 1 else { return false }
                    print("Verified the copy. Move \(path) to Trash? Type YES to confirm.")
                    return readLine() == "YES"
                }
                printActions(plan, verbose: false)
            } else {
                printActions(try tool.download(value, config: config, runtime: subcommand == "runtime-download", dryRun: dry), verbose: false)
            }
        case "uninstall-profile":
            let dry = arguments.popFlag("--dry-run")
            let config = try makeConfig(arguments: &arguments)
            try arguments.rejectUnknown()
            log?.start()
            printActions(try XcodesCompatibilityActions().removeSettings(config: config, dryRun: dry), verbose: false)
        case "install-profile":
            try xcodesInstallProfile(arguments: &arguments)
        case "doctor":
            try xcodesDoctor(arguments: &arguments)
        case "env":
            try xcodesEnv(arguments: &arguments)
        case "help", "-h", "--help":
            printXcodesHelp()
        default:
            throw CommandError("unknown xcodes command: \(subcommand)", exitCode: 64)
        }
    }

    private func xcodesInstallProfile(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let dryRun = arguments.popFlag("--dry-run")
        let policy = try dataPolicy(&arguments)
        let load = arguments.popFlag("--load")
        let verbose = arguments.popFlag("--verbose")
        let shell = arguments.popFlag("--shell")
        let app = arguments.popFlag("--app")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        log?.start()
        let actions = try XcodesCompatibilityActions().installProfile(
            config: config,
            toolPath: toolPath,
            load: load,
            dryRun: dryRun,
            localData: policy, shell: shell, app: app
        )
        printActions(actions, verbose: verbose)
    }

    private func xcodesDoctor(arguments: inout Arguments) throws {
        let json = arguments.popFlag("--json")
        let requireXcodes = arguments.popFlag("--require-xcodes")
        let strict = arguments.popFlag("--strict")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        let report = XcodesCompatibilityActions().doctor(
            config: config,
            requireXcodes: requireXcodes,
            strict: strict
        )
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report))
            print()
        } else {
            for check in report.checks {
                print(check.humanLine)
            }

            if report.passed {
                print("OK macos-offload xcodes doctor passed")
            } else {
                FileHandle.standardError.write(Data("FAIL macos-offload xcodes doctor found \(report.failureCount) issue(s)\n".utf8))
            }
        }

        if !report.passed {
            throw ExitRequested(code: 1)
        }
    }

    private func xcodesEnv(arguments: inout Arguments) throws {
        let subcommand = arguments.popCommand() ?? "help"

        switch subcommand {
        case "install":
            let directory = arguments.popOption("--directory")
            let dryRun = arguments.popFlag("--dry-run")
            let verbose = arguments.popFlag("--verbose")
            let resolvedDirectory: String
            var place: StorageConfig?
            if let directory {
                try arguments.rejectUnknown()
                resolvedDirectory = directory
            } else {
                let config = try makeConfig(arguments: &arguments)
                try arguments.rejectUnknown()
                resolvedDirectory = try config.appsDirectory()
                place = config
            }

            log?.start()
            let actions = try XcodesCompatibilityActions().installEnvironment(
                directory: resolvedDirectory,
                config: place,
                dryRun: dryRun
            )
            printActions(actions, verbose: verbose)
        case "help", "-h", "--help":
            printXcodesHelp()
        default:
            throw CommandError("unknown xcodes env command: \(subcommand)", exitCode: 64)
        }
    }

    private func installSystemLaunchd(arguments: inout Arguments) throws {
        let toolPath = arguments.popOption("--tool-path") ?? defaultToolPath()
        let dryRun = arguments.popFlag("--dry-run")
        let load = !arguments.popFlag("--no-load")
        let verbose = arguments.popFlag("--verbose")
        let config = try makeConfig(arguments: &arguments)
        try arguments.rejectUnknown()

        log?.start()
        let actions = try StorageActions().installLaunchd(
            config: config,
            toolPath: toolPath,
            scope: .system,
            load: load,
            dryRun: dryRun
        )
        printActions(actions, verbose: verbose)
    }

    private func sim(arguments: inout Arguments) throws {
        let subcommand = arguments.popCommand() ?? "help"
        func simulator() throws -> SimulatorActions { try SimulatorActions.installed(home: NSHomeDirectory()) }

        switch subcommand {
        case "runtimes":
            try arguments.rejectUnknown()
            print(try simulator().listRuntimes(), terminator: "")
        case "devices":
            let availableOnly = !arguments.popFlag("--all")
            try arguments.rejectUnknown()
            print(try simulator().listDevices(availableOnly: availableOnly), terminator: "")
        case "recreate":
            let name = try arguments.requireOption("--name")
            let deviceType = try arguments.requireOption("--device-type")
            let runtime = try arguments.requireOption("--runtime")
            let boot = arguments.popFlag("--boot")
            let timeout = Int(arguments.popOption("--boot-timeout") ?? "1800") ?? 1800
            try arguments.rejectUnknown()

            log?.start()
            let actions = try simulator().recreate(
                name: name,
                deviceType: deviceType,
                runtime: runtime,
                boot: boot,
                bootTimeoutSeconds: timeout
            )
            show(actions)
        case "reset":
            let name = try arguments.requireOption("--name")
            let deviceType = try arguments.requireOption("--device-type")
            let runtime = try arguments.requireOption("--runtime")
            let boot = arguments.popFlag("--boot")
            let verify = arguments.popFlag("--verify")
            let timeout = Int(arguments.popOption("--boot-timeout") ?? "1800") ?? 1800
            let screenshot = arguments.popOption("--screenshot")
            try arguments.rejectUnknown()

            log?.start()
            let actions = try simulator().reset(
                name: name,
                deviceType: deviceType,
                runtime: runtime,
                boot: boot,
                verify: verify,
                bootTimeoutSeconds: timeout,
                screenshotPath: screenshot
            )
            show(actions)
        case "verify":
            let name = arguments.popOption("--name")
            let udid = arguments.popOption("--udid")
            let timeout = Int(arguments.popOption("--boot-timeout") ?? "1800") ?? 1800
            let screenshot = arguments.popOption("--screenshot")
            try arguments.rejectUnknown()

            let actions = try simulator().verify(
                name: name,
                udid: udid,
                bootTimeoutSeconds: timeout,
                screenshotPath: screenshot
            )
            actions.forEach { print($0) }
        case "open":
            let name = arguments.popOption("--name")
            let udid = arguments.popOption("--udid")
            let timeout = Int(arguments.popOption("--boot-timeout") ?? "1800") ?? 1800
            try arguments.rejectUnknown()

            let actions = try simulator().open(
                name: name,
                udid: udid,
                bootTimeoutSeconds: timeout
            )
            actions.forEach { print($0) }
        case "help":
            try arguments.rejectUnknown()
            printSimHelp()
        default:
            throw CommandError("unknown sim command: \(subcommand)", exitCode: 64)
        }
    }

    private func wrapper(arguments: [String], kind: WrapperKind) throws {
        // Only the options the shim put in front are ours. The rest is the user's command.
        let invocation = WrapperInvocation.split(arguments)
        let root = try RootResolver.resolveRoot(explicitRoot: invocation.root, home: invocation.home ?? NSHomeDirectory())
        let config = StorageConfig(root: root, home: invocation.home ?? NSHomeDirectory())
        try WrapperRunner().run(kind, arguments: invocation.toolArguments, config: config)
    }

    private func reporter() -> StepReporter {
        StepReporter { line in
            print(line)
            fflush(stdout)
        }
    }

    /// Shows the plan, then does the work and shows each copy, then the measured free space.
    private func transfer(_ plan: TransferPlan, home: String, dryRun: Bool, away: Bool = true,
                          _ work: (MountActions) throws -> [String]) throws -> [String] {
        plan.lines.forEach { print($0) }
        fflush(stdout)
        let reporter = reporter()
        defer { reporter.finish() }
        var actions = MountActions()
        actions.onStep = { reporter.step($0) }
        let before = StorageSpace.macFree(home: home)
        let result = try work(actions)
        reporter.finish()
        let after = StorageSpace.macFree(home: home)
        if !dryRun, plan.bytes > 0, let line = StorageSpace.change(before: before, after: after, moved: away ? plan.bytes : 0) { print(line) }
        return result
    }

    private func show(_ lines: [String]) {
        lines.forEach { print($0) }
        log?.record(lines)
    }

    private func printActions(_ actions: [String], verbose: Bool) {
        let messages = ActionLogFormatter.messages(for: actions)
        log?.record(messages)
        if messages.isEmpty {
            print("OK no changes needed")
        } else {
            messages.forEach { print("==> \($0)") }
        }

        if verbose {
            if !messages.isEmpty {
                print()
            }
            print("Commands:")
            actions.forEach { print("  \($0)") }
        }
    }

    private func mountKind(_ value: String?) throws -> MountKind {
        guard let value, let kind = MountKind(rawValue: value) else {
            throw CommandError("expected mount kind: devices or caches", exitCode: 64)
        }
        return kind
    }

    private func launchdScope(_ value: String) throws -> LaunchdScope {
        guard let scope = LaunchdScope(rawValue: value) else {
            throw CommandError("expected launchd scope: user, system, or all", exitCode: 64)
        }
        return scope
    }

    private func makeConfig(arguments: inout Arguments, explicitShimDir: String? = nil) throws -> StorageConfig {
        let explicitRoot = arguments.popOption("--root")
        let explicitHome = arguments.popOption("--home")
        let root = try RootResolver.resolveRoot(explicitRoot: explicitRoot, home: explicitHome ?? NSHomeDirectory())
        return StorageConfig(root: root, home: explicitHome ?? NSHomeDirectory(), shimDirectory: explicitShimDir)
    }

    private func defaultToolPath() -> String {
        if let executablePath = Bundle.main.executablePath {
            return executablePath
        }

        let argument = CommandLine.arguments[0]
        if argument.hasPrefix("/") {
            return argument
        }

        return "\(FileManager.default.currentDirectoryPath)/\(argument)"
    }

    private func verificationHome(environment: [String: String]) -> String {
        if let sudoUser = environment["SUDO_USER"], !sudoUser.isEmpty {
            return "/Users/\(sudoUser)"
        }
        return NSHomeDirectory()
    }

    private func environmentFlag(_ value: String?) -> Bool {
        guard let value else {
            return false
        }
        switch value {
        case "1", "true", "TRUE", "yes", "YES":
            return true
        default:
            return false
        }
    }

    private func printHelp(_ topic: HelpTopic) {
        switch topic {
        case .general: printHelp()
        case .mounts: printMountsHelp()
        case .sim: printSimHelp()
        case .xcodes: printXcodesHelp()
        case .daemon: printDaemonHelp()
        case .launchd: printLaunchdHelp()
        }
    }

    private func printHelp() {
        print(
            """
            macos-offload manages external Xcode and CoreSimulator storage.

            Usage:
              macos-offload setup [--root PATH] [--home PATH] [--add LIST] [--except LIST] [--clean-caches|--keep-caches] [--shell|--no-shell] [--no-load] [--yes] [--dry-run]
              macos-offload doctor [--root PATH] [--home PATH] [--require-shims] [--skip-simctl] [--strict] [--json]
              macos-offload repair [--root PATH] [--home PATH] [--shim-dir PATH] [--scope user|system|all] [--migrate|--backup-only] [--profile default|yolo] [--only LIST] [--except LIST] [--install-shims] [--load] [--dry-run] [--verbose]
              macos-offload init [--root PATH] [--dry-run] [--no-create-images] [--verbose]
              macos-offload mount devices [--root PATH] [--dry-run] [--verbose]
              macos-offload unmount devices [--root PATH] [--dry-run] [--verbose]
              macos-offload install-shims [--root PATH] [--shim-dir PATH] [--dry-run] [--verbose]
              macos-offload daemon install [--root PATH] [--home PATH] [--no-load] [--dry-run] [--verbose]
              macos-offload launchd install [--root PATH] [--home PATH] [--no-load] [--dry-run] [--verbose]
              macos-offload mounts install [--root PATH] [--home PATH] [--scope user|system|all] [--migrate|--backup-only] [--profile default|yolo] [--only LIST] [--except LIST] [--load] [--dry-run] [--verbose]
              macos-offload mounts repair [--root PATH] [--home PATH] [--scope user|system|all] [--migrate|--backup-only] [--profile default|yolo] [--only LIST] [--except LIST] [--load] [--dry-run] [--verbose]
              macos-offload mounts uninstall [--root PATH] [--home PATH] [--scope user|system|all] [--only LIST] [--except LIST] [--unload] [--on-reboot] [--dry-run] [--verbose]
              macos-offload mounts restore [--root PATH] [--home PATH] [--only LIST] [--unload] [--leave-on-ssd] [--dry-run] [--verbose]
              macos-offload mounts recover [--root PATH] [--home PATH] [--dry-run] [--verbose]
              macos-offload eject [--sleep] [--root PATH] [--home PATH] [--dry-run] [--verbose]
              macos-offload mounts eject [--sleep] [--root PATH] [--home PATH] [--dry-run] [--verbose]
              macos-offload mounts status [--root PATH] [--home PATH] [--scope user|system|all] [--json] [--verbose]
              macos-offload mounts verify --scratch-root PATH [--mode user|e2e] [--home PATH] [--runtime ID] [--device-type ID] [--keep-artifacts] [--allow-sim-delete]
              macos-offload mounts compact [--only ID,...] [--detach] [--root PATH] [--home PATH] [--dry-run]
              macos-offload mounts flush [--root PATH] [--home PATH]
              macos-offload mounts reserve [--root PATH] [--home PATH] [--release|--restore [--size-mb N]] [--dry-run]
              macos-offload components [--root PATH] [--home PATH] [--json]
              macos-offload tools run ID[,ID] [--root PATH] [--home PATH] -- COMMAND [ARGUMENTS]
              macos-offload tools env [--root PATH] [--home PATH]
              macos-offload tools clean [--root PATH] [--home PATH] [--yes] [--dry-run]
              macos-offload tools adopt|import|export ID PATH [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes install VERSION [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes adopt PATH [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes run Xcode.app [--root PATH] [--home PATH] -- COMMAND [ARGUMENTS]
              macos-offload xcodes runtime-download VERSION [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes runtime-import PATH [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes uninstall-profile [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes install-profile [--shell] [--app] [--root PATH] [--home PATH] [--migrate|--backup-only] [--load] [--dry-run] [--verbose]
              macos-offload xcodes doctor [--root PATH] [--home PATH] [--require-xcodes] [--strict] [--json]
              macos-offload xcodes env install [--root PATH] [--home PATH] [--directory PATH] [--dry-run] [--verbose]
              macos-offload install-launchd [--root PATH] [--home PATH] [--scope user|system|all] [--load] [--dry-run] [--verbose]
              macos-offload uninstall-launchd [--root PATH] [--home PATH] [--scope user|system|all] [--unload] [--dry-run] [--verbose]
              macos-offload sim runtimes
              macos-offload sim devices [--all]
              macos-offload sim recreate --name NAME --device-type TYPE --runtime RUNTIME [--boot] [--boot-timeout SECONDS]
              macos-offload sim reset --name NAME --device-type TYPE --runtime RUNTIME [--boot] [--verify] [--boot-timeout SECONDS] [--screenshot PATH]
              macos-offload sim verify (--name NAME | --udid UDID) [--boot-timeout SECONDS] [--screenshot PATH]
              macos-offload sim open (--name NAME | --udid UDID) [--boot-timeout SECONDS]

            Commands that change something are logged in ~/Library/Logs/macos-offload.log.
            """
        )
    }

    private func printDaemonHelp() {
        print(
            """
            Root CoreSimulator mount daemons are retired.

            Usage:
              macos-offload daemon install [--root PATH] [--home PATH] [--no-load] [--dry-run] [--verbose]
            """
        )
    }

    private func printLaunchdHelp() {
        print(
            """
            Root CoreSimulator mount daemons are retired.

            Usage:
              macos-offload launchd install [--root PATH] [--home PATH] [--no-load] [--dry-run] [--verbose]
            """
        )
    }

    private func printMountsHelp() {
        print(
            """
            macos-offload mounts manages APFS sparsebundle mountpoints at Apple paths.

            Usage:
              macos-offload mounts install [--root PATH] [--home PATH] [--scope user|system|all] [--migrate|--backup-only] [--profile default|yolo] [--only LIST] [--except LIST] [--load] [--dry-run] [--verbose]
              macos-offload mounts repair [--root PATH] [--home PATH] [--scope user|system|all] [--migrate|--backup-only] [--profile default|yolo] [--only LIST] [--except LIST] [--load] [--dry-run] [--verbose]
              macos-offload mounts uninstall [--root PATH] [--home PATH] [--scope user|system|all] [--only LIST] [--except LIST] [--unload] [--on-reboot] [--dry-run] [--verbose]
              macos-offload mounts restore [--root PATH] [--home PATH] [--only LIST] [--unload] [--leave-on-ssd] [--dry-run] [--verbose]
              macos-offload mounts recover [--root PATH] [--home PATH] [--dry-run] [--verbose]
              macos-offload mounts eject [--sleep] [--root PATH] [--home PATH] [--dry-run] [--verbose]
              macos-offload mounts status [--root PATH] [--home PATH] [--scope user|system|all] [--json] [--verbose]
              macos-offload mounts verify --scratch-root PATH [--mode user|e2e] [--home PATH] [--runtime ID] [--device-type ID] [--keep-artifacts] [--allow-sim-delete]
              macos-offload mounts compact [--only ID,...] [--detach] [--root PATH] [--home PATH] [--dry-run]
              macos-offload mounts flush [--root PATH] [--home PATH]
              macos-offload mounts reserve [--root PATH] [--home PATH] [--release|--restore [--size-mb N]] [--dry-run]

            Compact gives the space of deleted files back to the SSD. It makes an image as
            small as possible for a moment and then puts its old size back. Images must be
            detached. With --detach it detaches idle images and mounts them again.
            If it was stopped halfway, run mounts recover or mounts repair.
            Unlock encrypted volumes in Finder or Disk Utility before mounting.
            New disposable tool caches use .noindex and request backup exclusion.

            Existing local data requires --migrate (verify a copy inside an empty image)
            or --backup-only (keep the verified backup without importing it).
            Restore copies mounted data back to empty internal folders. Files of optional tools
            that it cannot bring back stop it, unless you add --leave-on-ssd. Recover reverses
            an interrupted operation. Eject stops tools and ejects the external disk.
            Add --sleep to request sleep only after confirming ejection. Active builds
            block this request. The agent checks the SSD again on wake. If local files block
            a mount, review the notified repair command with --dry-run first.

            The default includes runtime installer downloads. The yolo profile adds
            xcode-apps and writable runtimes. Choose --profile yolo --only runtime-image
            for the read-only alternative. An unplug can crash running tools.
            A first install moves every component of the default profile. Later installs keep
            what is installed and add what --profile or --only names. LIST is separated by commas.
            On an existing install, --except alone adds nothing. Uninstall --only LIST removes
            the named components. Uninstall --except LIST keeps those and removes the rest.
            Components named with --except on install, repair or setup, and components that you
            remove or restore one by one, stay on this Mac until you name them with --only or --add.
            To remove the entire user install, run macos-offload mounts uninstall --scope user --unload.
            Run macos-offload components for macOS requirements. Only user-owned paths are mounted.
            CoreSimulator system paths remain on the internal volume.
            """
        )
    }

    private func printSimHelp() {
        print(
            """
            macos-offload sim manages CoreSimulator devices through standard simctl.
            Reset and recreate delete the original by UDID after creation and any requested
            checks succeed. Duplicate names stop replacement. Use reset --verify to test
            the new device before removing the old one.

            Usage:
              macos-offload sim runtimes
              macos-offload sim devices [--all]
              macos-offload sim recreate --name NAME --device-type TYPE --runtime RUNTIME [--boot] [--boot-timeout SECONDS]
              macos-offload sim reset --name NAME --device-type TYPE --runtime RUNTIME [--boot] [--verify] [--boot-timeout SECONDS] [--screenshot PATH]
              macos-offload sim verify (--name NAME | --udid UDID) [--boot-timeout SECONDS] [--screenshot PATH]
              macos-offload sim open (--name NAME | --udid UDID) [--boot-timeout SECONDS]
            """
        )
    }

    private func printXcodesHelp() {
        print(
            """
            macos-offload xcodes configures transparent storage for xcodes and Apple tools.

            Usage:
              macos-offload xcodes install VERSION [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes adopt PATH [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes run Xcode.app [--root PATH] [--home PATH] -- COMMAND [ARGUMENTS]
              macos-offload xcodes runtime-download VERSION [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes runtime-import PATH [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes uninstall-profile [--root PATH] [--home PATH] [--dry-run]
              macos-offload xcodes install-profile [--shell] [--app] [--root PATH] [--home PATH] [--migrate|--backup-only] [--load] [--dry-run] [--verbose]
              macos-offload xcodes doctor [--root PATH] [--home PATH] [--require-xcodes] [--strict] [--json]
              macos-offload xcodes env install [--root PATH] [--home PATH] [--directory PATH] [--dry-run] [--verbose]

            The profile refreshes XCODES_DIRECTORY at login. --shell manages a .zshrc block.
            --app sets installPath and localPath while Xcodes.app is closed. uninstall-profile
            restores previous settings. Use run to set DEVELOPER_DIR for just one command.
            runtime-import copies the runtimes in Apple's DMG, or a .simruntime, to the
            writable runtimes mount. Without that mount it keeps the DMG for the explicit
            runtime-image mount, which only simctl sees. Install aria2 so that downloads go
            straight to the SSD, not through the internal disk. Save work before disconnecting the SSD.
            It does not install xcrun, simctl, or xcodebuild shims.
            """
        )
    }
}

struct Arguments {
    private var values: [String]

    init(_ values: [String]) {
        self.values = values
    }

    var remaining: [String] {
        values
    }

    mutating func popCommand() -> String? {
        guard !values.isEmpty else {
            return nil
        }
        return values.removeFirst()
    }

    mutating func popFlag(_ flag: String) -> Bool {
        guard let index = values.firstIndex(of: flag) else {
            return false
        }
        values.remove(at: index)
        return true
    }

    mutating func popOption(_ name: String) -> String? {
        if let index = values.firstIndex(of: name) {
            // Leave an incomplete option for rejectUnknown(). Consuming it as nil
            // could turn a scoped operation into the default, wider one.
            guard index + 1 < values.count, !values[index + 1].hasPrefix("--") else { return nil }
            values.remove(at: index)
            return values.remove(at: index)
        }

        let prefix = "\(name)="
        if let index = values.firstIndex(where: { $0.hasPrefix(prefix) }) {
            let value = String(values[index].dropFirst(prefix.count))
            values.remove(at: index)
            return value
        }

        return nil
    }

    mutating func requireOption(_ name: String) throws -> String {
        guard let value = popOption(name), !value.isEmpty else {
            throw CommandError("missing required option: \(name)", exitCode: 64)
        }
        return value
    }

    func rejectUnknown() throws {
        guard values.isEmpty else {
            throw CommandError("unknown argument(s): \(values.joined(separator: " "))", exitCode: 64)
        }
    }
}
