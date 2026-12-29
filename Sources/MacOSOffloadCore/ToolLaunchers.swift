import Darwin
import Foundation

/// The commands in `~/.local/bin` that start other tools with their storage on the disk.
struct ToolLaunchers {
    let config: StorageConfig
    let ids: [String]
    /// Components that came with the default profile and were not named. A launcher that cannot
    /// be written is no reason to refuse everything else.
    var optional: Set<String> = []
    private var directory: String { config.home + "/.local/bin" }
    private var commands: [(String,String)] {
        Self.commands.filter { ids.contains($0.0) }
    }
    static let commands = [("homebrew","brew"),("cargo","cargo"),("uv","uv"),("uv","uvx"),("go","go"),("pip","pip"),("pip","pip3"),
                           ("swiftpm","swift"),("bun","bun"),("bun","bunx"),("gradle","gradle"),("cocoapods","pod"),("npm","npm"),("npm","npx"),
                           ("rustup","rustup"),("pnpm","pnpm"),("colima","colima")]
    /// `tools run` and `tools env` work without these, or their folder is a mount.
    private static func isExtra(_ id: String) -> Bool { !["homebrew", "npm"].contains(id) }
    var search = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
    /// Where programs usually are. A repair over ssh has only a short PATH.
    var usual = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/local/go/bin", "/usr/bin"]

    private func found(_ name: String) -> String? {
        search.map { $0 + "/" + name }.first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func hasProgram(_ name: String) -> Bool {
        search.contains { folder in
            folder.hasPrefix("/") && !PathMatching.same(folder, directory) && FileManager.default.isExecutableFile(atPath: folder + "/" + name)
        }
    }

    /// Whether a program that is not on PATH is on this Mac or on the disk all the same.
    private func canComeBack(_ name: String) -> Bool {
        if !ToolMount.awayManagers(of: name, ids: ids, config: config).isEmpty { return true }
        let own = [".cargo/bin", ".bun/bin", "Library/pnpm", "Library/pnpm/bin", ".volta/bin", ".asdf/shims", ".local/share/mise/shims"]
        var folders: [String] = usual + own.map { config.home + "/" + $0 }
        let versions = config.home + "/.nvm/versions/node"
        folders += ((try? FileManager.default.contentsOfDirectory(atPath: versions)) ?? []).map { versions + "/" + $0 + "/bin" }
        return folders.contains { FileManager.default.isExecutableFile(atPath: $0 + "/" + name) }
    }

    /// Every launcher is a link to this tool, which reads its own name. A script would lose the
    /// `DYLD_*` variables. Without the tool the link leads nowhere, and shells go on to the next
    /// program on PATH, so a missing tool never strands the package manager that installs it.
    static func isLauncher(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)).map { ($0 as NSString).lastPathComponent } == "macos-offload"
    }

    private func existing(_ name: String) throws -> String? {
        let path = directory + "/" + name
        try StorageTransfer.checkPath(directory, below: config.home)
        guard try StorageTransfer.info(path) != nil else { return nil }
        guard Self.isLauncher(path) else {
            throw CommandError("preserving unrelated file at \(path)", exitCode: 78)
        }
        return try FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    func install(_ binary: String, dryRun: Bool, undo: inout [() throws -> Void]) throws -> [String] {
        guard !commands.isEmpty else { return [] }
        guard binary.hasPrefix("/"), (binary as NSString).lastPathComponent == "macos-offload" else {
            throw CommandError("launchers need the full path of macos-offload, not \(binary)", exitCode: 78)
        }
        var plan: [String] = []
        var skipped: Set<String> = []
        func skip(_ id: String, _ name: String, _ error: Error) throws {
            guard optional.contains(id) || Self.isExtra(id) else { throw error }
            skipped.insert(name)
            let reason = (error as? CommandError)?.message ?? error.localizedDescription
            guard ToolMount(id) == nil else {
                plan.append("Warning: could not set up the \(name) launcher, which explains a missing SSD. \(name) uses the SSD without it. \(reason).")
                return
            }
            plan.append("Warning: could not set up the \(name) launcher, so \(name) may use its normal cache on this Mac. \(reason). Resolve this and run mounts repair to use the SSD\(ToolStorage.shellIDs.contains(id) ? ", or use tools env in your shell" : "").")
        }
        var pending: [(String, String, String?)] = []
        var absent: [String] = []
        var stale: [(String, String)] = []
        for (id, name) in commands {
            // Scripts look for these names to learn whether the program exists.
            if !hasProgram(name) {
                let old = (try? existing(name)) ?? nil
                if let old, !canComeBack(name) { stale.append((name, old)) }
                if old == nil ? access(directory + "/" + name, F_OK) != 0 : stale.last?.0 == name {
                    absent.append(name)
                    skipped.insert(name)
                    continue
                }
            }
            do { pending.append((id, name, try existing(name))) } catch { try skip(id, name, error) }
        }
        for (id, name, old) in pending {
            do { try link(id, name, old) } catch { try skip(id, name, error) }
        }
        for (name, old) in stale {
            let path = directory + "/" + name
            if !dryRun {
                guard try existing(name) == old, unlink(path) == 0 else { continue }
                undo.append {
                    guard try StorageTransfer.info(path) == nil else { return }
                    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: old)
                }
            }
            plan.append("Remove the launcher \(path), because \(name) is not on this Mac any more")
        }
        func link(_ id: String, _ name: String, _ old: String?) throws {
            let path = directory + "/" + name
            let use = "Use \(path) for \(id) storage"
            if dryRun || old == binary { plan.append(use); return }
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            func replace(with target: String) throws {
                let stage = directory + "/.offload-" + UUID().uuidString
                defer { unlink(stage) }
                try FileManager.default.createSymbolicLink(atPath: stage, withDestinationPath: target)
                guard rename(stage, path) == 0 else { throw CommandError("cannot update launcher \(path)") }
            }
            if old == nil {
                // Never replaces a file that appeared meanwhile.
                try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: binary)
            } else {
                try replace(with: binary)
            }
            plan.append(use)
            undo.append {
                guard try existing(name) == binary else { return }
                if let old { try replace(with: old) } else { try FileManager.default.removeItem(atPath: path) }
            }
        }
        if !absent.isEmpty {
            plan.append("No launcher for \(absent.joined(separator: ", ")), not found on PATH. Run mounts repair after you install one.")
        }
        let hidden = dryRun ? [] : commands.map(\.1).filter { name in
            !skipped.contains(name) && found(name).map { PathMatching.same($0, directory + "/" + name) } != true
        }
        if !hidden.isEmpty {
            plan.append("Warning: put \(directory) first on PATH to activate the launchers for \(hidden.joined(separator: ", "))")
        }
        return plan
    }

    /// Says what it removed and what it left.
    func remove(dryRun: Bool = false) -> [String] {
        var lines: [String] = []
        for (_, name) in commands {
            do {
                guard try existing(name) != nil else { continue }
                if !dryRun { try FileManager.default.removeItem(atPath: directory + "/" + name) }
                lines.append("Remove the \(name) launcher")
            } catch { lines.append("Kept \(directory)/\(name): \(error)") }
        }
        return lines
    }
}

extension MountActions {
    /// Shells remember where they found a command.
    public static let reopenTerminal = "Open a new terminal. Terminals that are open now still look for the removed wrappers."

    /// Takes away the launchers of `ids`, and with a whole install also the wrappers and the lines
    /// in the shell file. `advice` belongs at the very end, and is empty when nothing was removed.
    func removeCommands(_ ids: [String], whole: Bool, config: StorageConfig, dryRun: Bool) -> (lines: [String], advice: [String]) {
        var lines = ToolLaunchers(config: config, ids: ids).remove(dryRun: dryRun)
        if ids.contains("homebrew") {
            let settings = HomebrewSettings(config: config)
            do { if try settings.remove(dryRun: dryRun) { lines.append("Take HOMEBREW_CACHE out of \(settings.file)") } }
            catch { lines.append("Kept \(settings.file): \(describe(error))") }
        }
        if whole {
            lines += StorageActions.removeShims(config: config, dryRun: dryRun)
            lines += ShellSettings.remove(config: config, runner: runner, dryRun: dryRun)
        }
        return (lines, lines.contains { $0.hasPrefix("Remove the ") } ? [Self.reopenTerminal] : [])
    }
}

/// A tool whose folder is a mount. Its launcher only explains why the tool cannot work.
struct ToolMount {
    let id: String
    let content: String

    init?(_ id: String) {
        switch id {
        case "rustup": content = "the Rust toolchains are"
        case "pnpm": content = "the pnpm store is"
        case "colima": content = "the Colima virtual machines are"
        default: return nil
        }
        self.id = id
    }

    /// Commands of pnpm that open the store. The others work without it.
    private static let storeCommands: Set<String> = [
        "install", "i", "add", "update", "up", "upgrade", "remove", "rm", "uninstall", "un", "ci", "dlx", "create", "fetch",
        "import", "rebuild", "rb", "prune", "dedupe", "deploy", "store", "link", "ln", "patch", "patch-commit", "patch-remove"
    ]

    private func needsFolder(_ arguments: [String]) -> Bool {
        if let first = arguments.first, ["--version", "-V", "--help", "-h", "help"].contains(first) { return false }
        guard id == "pnpm" else { return true }
        var isValue = false
        let command = arguments.first { word in
            if isValue { isValue = false; return false }
            isValue = ["-C", "--dir", "-F", "--filter"].contains(word)
            return !word.hasPrefix("-")
        }
        return command.map(Self.storeCommands.contains) == true
    }

    /// Programs that install other programs in their folder. Nil: any program but brew.
    private static let managers: [(id: String, programs: Set<String>?)] = [("nvm", ["npm", "npx", "pnpm", "bun", "bunx"]), ("mise", nil)]

    /// The installed ones that can have `name` and are not mounted now.
    static func awayManagers(of name: String, ids: [String], config: StorageConfig) -> [String] {
        managers.map(\.id).filter { id in
            guard ids.contains(id), let manager = managers.first(where: { $0.id == id }),
                  manager.programs?.contains(name) ?? (name != "brew"),
                  let mount = Components.mounts(ids: [id], config: config).first else { return false }
            return !isMounted(mount.mountPoint, home: config.home)
        }
    }

    /// The value after an option of pnpm, as `--name value` or `--name=value`.
    private static func value(of names: [String], in arguments: [String]) -> String? {
        let words = Array(arguments.prefix { $0 != "--" })
        for (index, word) in words.enumerated() {
            if names.contains(word), index + 1 < words.count { return words[index + 1] }
            for name in names where word.hasPrefix(name + "=") { return String(word.dropFirst(name.count + 1)) }
        }
        return nil
    }

    /// Whether the user keeps the pnpm store somewhere else. Which files set it depends on the
    /// version, so ask pnpm. Nil when it does not say.
    ///
    /// `config get` only reads. `store path` would make files to try links with, and pnpm 10
    /// would download the version that the project names.
    static func hasOwnStore(_ program: String, _ arguments: [String], mountPoint: String, home: String,
                            timeoutSeconds: TimeInterval = 10) -> Bool? {
        func isElsewhere(_ store: String) -> Bool {
            let path = store.hasPrefix("~/") ? home + store.dropFirst() : store
            return !PathMatching.same(path, mountPoint) && !PathMatching.isDescendant(path, of: mountPoint)
        }
        if let given = value(of: ["--store-dir"], in: arguments) { return isElsewhere(given) }
        let project = value(of: ["-C", "--dir"], in: arguments).map { ["--dir", $0] } ?? []
        let environment = [
            WrapperRunner.bypassVariable: "1", "npm_config_manage_package_manager_versions": "false", "pnpm_config_pm_on_fail": "ignore",
            "COREPACK_ENABLE_NETWORK": "0", "COREPACK_ENABLE_AUTO_PIN": "0", "COREPACK_ENABLE_DOWNLOAD_PROMPT": "0"
        ]
        guard let result = try? SystemCommandRunner().run(program, arguments: project + ["config", "get", "store-dir"],
                                                          environment: environment, timeoutSeconds: timeoutSeconds),
              result.succeeded else { return nil }
        let store = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if store.isEmpty || store == "undefined" { return false }
        // Anything else, such as a message of a version manager, is no answer.
        return ["/", "~/", "."].contains { store.hasPrefix($0) } && !store.contains("\n") ? isElsewhere(store) : nil
    }

    func require(_ arguments: [String], program: String, config: StorageConfig, saved: MountConfiguration, environment: [String: String]) throws {
        guard saved.components?.contains(id) == true, let mount = Components.mounts(ids: [id], config: config).first else { return }
        guard Components.otherFolder(id, than: mount.mountPoint, home: config.home, environment: environment) == nil,
              needsFolder(arguments), !Self.isMounted(mount.mountPoint, home: config.home) else { return }
        var bypass = ""
        if id == "pnpm" {
            if Self.hasOwnStore(program, arguments, mountPoint: mount.mountPoint, home: config.home) == true { return }
            bypass = ". If your store is somewhere else, run it with \(WrapperRunner.bypassVariable)=1"
        }
        throw CommandError("macos-offload: \(content) on the SSD, which is not ready. Connect it and try again. "
            + "If it is connected, run macos-offload mounts status" + bypass, exitCode: 69)
    }

    /// After an unplug the mount can stay for a moment, but nothing in it can be read.
    private static func isMounted(_ path: String, home: String) -> Bool {
        guard let folder = try? StorageTransfer.info(path), let base = try? StorageTransfer.info(home), folder.st_dev != base.st_dev,
              let stream = opendir(path) else { return false }
        defer { closedir(stream) }
        return readdir(stream) != nil
    }

    /// Whether this cargo is the one of rustup, which starts the cargo of a toolchain. It is a
    /// link to rustup or lies next to it. Homebrew also has a cargo of its own.
    static func isFromRustup(_ program: String) -> Bool {
        let real = realpath(program, nil).map { pointer -> String in defer { free(pointer) }; return String(cString: pointer) } ?? program
        let folder = (real as NSString).deletingLastPathComponent
        return (real as NSString).lastPathComponent.hasPrefix("rustup") || access(folder + "/rustup", X_OK) == 0
    }
}

/// This tool, started under the name of another one.
public struct LauncherCall {
    let id: String
    let name: String
    let path: String

    /// Nil when this process was started as macos-offload.
    public init?() {
        guard let path = Self.startedPath() else { return nil }
        self.init(path: path)
    }

    /// The path as it was started, with links in it. The first argument can be anything.
    static func startedPath() -> String? {
        var size = UInt32(PATH_MAX)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        return URL(fileURLWithPath: buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }).standardizedFileURL.path
    }

    init?(path: String) {
        let name = (path as NSString).lastPathComponent
        guard let id = ToolLaunchers.commands.first(where: { $0.1 == name })?.0 else { return nil }
        (self.id, self.name, self.path) = (id, name, path)
    }

    private var home: String {
        let ending = "/.local/bin/" + name
        return path.hasSuffix(ending) ? String(path.dropLast(ending.count)) : NSHomeDirectory()
    }

    /// Resolved on every call, so that version managers on PATH still work.
    public func run(_ arguments: [String]) throws -> Never {
        let environment = ProcessInfo.processInfo.environment
        guard let (program, guardValue) = Self.next(name, environment: environment, isLauncher: Self.isThisTool) else {
            throw notFound()
        }
        setenv(Self.variable, guardValue, 1)
        guard environment[WrapperRunner.bypassVariable] != "1" else {
            try WrapperRunner().exec(program, arguments: arguments, environment: [Self.variable: guardValue])
        }
        let place = StorageConfig(root: "/", home: home)
        let saved = Result { try MountLifecycleFiles.loadConfiguration(config: place, fileManager: .default) }
        if case .success(nil) = saved {
            try WrapperRunner().exec(program, arguments: arguments, environment: [Self.variable: guardValue])
        }
        let known = (try? saved.get()).flatMap { $0 }
        let config = known.map { place.replacingRoot($0.rootPath) } ?? place
        let folder = name == "cargo" && ToolMount.isFromRustup(program) ? ToolMount("rustup") : ToolMount(id)
        if let known { try folder?.require(name == "cargo" ? [] : arguments, program: program, config: config, saved: known, environment: environment) }
        if ToolMount(id) != nil {
            try WrapperRunner().exec(program, arguments: arguments, environment: [Self.variable: guardValue])
        }
        try MountActions().runTools([id], command: [program] + arguments, config: config, shim: true)
    }

    /// The program can be in a folder of nvm or mise that is on the disk.
    private func notFound() -> CommandError {
        let place = StorageConfig(root: "/", home: home)
        guard let saved = (try? MountLifecycleFiles.loadConfiguration(config: place, fileManager: .default)) ?? nil,
              let manager = ToolMount.awayManagers(of: name, ids: saved.components ?? [], config: place).first else {
            return CommandError("macos-offload: \(name) not found after the launcher on PATH", exitCode: 127)
        }
        let actions = MountActions()
        let config = place.replacingRoot(saved.rootPath)
        var isAway = false
        do { _ = try actions.resolvedConfig(config) } catch { isAway = actions.storageProblem(error, config: config).isAway }
        return CommandError("macos-offload: \(name) not found. It may be on the SSD, " + (isAway
            ? "which is offline. Connect it and try again"
            : "where \(manager) is not mounted. Run macos-offload mounts status"), exitCode: 69)
    }

    private static let variable = "MACOS_OFFLOAD_LAUNCHED"

    private static func isThisTool(_ path: String) -> Bool {
        func file(_ path: String) -> stat? { var node = stat(); return stat(path, &node) == 0 ? node : nil }
        guard let mine = Bundle.main.executablePath.flatMap(file), let other = file(path) else { return false }
        return mine.st_dev == other.st_dev && mine.st_ino == other.st_ino || ToolLaunchers.isLauncher(path)
    }

    /// The next program of this name on PATH, and what the next launcher must know about it.
    ///
    /// A version manager can start this launcher again in the same process, and so can a program
    /// such as cargo-lint. Only after five starts of one program within ten seconds is it a loop.
    /// Then go on to the next program on PATH and count again.
    ///
    /// Your own wrapper can also start the launcher as a child, which starts the wrapper again.
    /// Children inherit the depth. No real build starts one tool inside itself this often, so
    /// at the limit the last program is skipped for good.
    static func next(_ name: String, environment: [String: String], pid: Int32 = getpid(),
                     now: Int = Int(Date().timeIntervalSince1970), isLauncher: (String) -> Bool) -> (program: String, value: String)? {
        var count = 0, since = now, depth = 0
        var tried: [String] = [], skipped: [String] = []
        // pid:name:count:since:depth:number of skipped programs, then those, then the tried ones.
        let parts = (environment[variable] ?? "").components(separatedBy: ":")
        if parts.count > 6, parts[1] == name, let starts = Int(parts[2]), let first = Int(parts[3]),
           let level = Int(parts[4]), let number = Int(parts[5]), 0..<(parts.count - 6) ~= number {
            depth = level
            skipped = Array(parts[6..<(6 + number)])
            let programs = Array(parts[(6 + number)...])
            if parts[0] != String(pid) {
                depth += 1
                if depth >= depthLimit, let last = programs.last {
                    skipped.append(last)
                    depth = 0
                }
            } else if 1...5 ~= starts, 0...10 ~= now - first {
                (count, since, tried) = (starts, first, programs)
            }
        }
        for folder in (environment["PATH"] ?? "").components(separatedBy: ":") where folder.hasPrefix("/") {
            let program = folder + "/" + name
            var node = stat()
            guard stat(program, &node) == 0, node.st_mode & S_IFMT == S_IFREG, access(program, X_OK) == 0,
                  !isLauncher(program), !skipped.contains(program) else { continue }
            if tried.contains(program) {
                guard tried.last == program, count < 5 else { continue }
            } else {
                (count, since) = (0, now)
                tried.append(program)
            }
            let fields = ["\(pid)", name, "\(count + 1)", "\(since)", "\(depth)", "\(skipped.count)"]
            return (program, (fields + skipped + tried).joined(separator: ":"))
        }
        return nil
    }

    private static let depthLimit = 20
}
