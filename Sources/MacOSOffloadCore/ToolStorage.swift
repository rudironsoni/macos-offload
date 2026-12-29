import Darwin
import Foundation

/// Per-process settings and product-owned stores. Tools that also start without a launcher,
/// such as IDEs, have a mounted folder instead. See `Components`.
struct ToolStorage: Sendable {
    let id: String
    let title: String
    let tier: ComponentTier
    let variables: [String]
    init(_ id: String, _ title: String, _ tier: ComponentTier, _ variables: String...) {
        self.id = id
        self.title = title
        self.tier = tier
        self.variables = variables
    }

    static let all: [Self] = [
        .init("homebrew", "Homebrew downloads", .standard, "HOMEBREW_CACHE"),
        .init("cargo", "Cargo home and registry", .standard, "CARGO_HOME"),
        .init("uv", "uv cache", .standard, "UV_CACHE_DIR"),
        .init("go", "Go build and module caches", .standard),
        .init("pip", "pip cache", .standard, "PIP_CACHE_DIR"),
        .init("swiftpm", "SwiftPM shared cache", .standard),
        .init("bun", "Bun install cache", .standard, "BUN_INSTALL_CACHE_DIR"),
        .init("gradle", "Gradle user home", .standard, "GRADLE_USER_HOME"),
        .init("cocoapods", "CocoaPods cache", .standard, "CP_CACHE_DIR"),
        .init("npm", "npm and npx cache", .yolo, "npm_config_cache", "NPM_CONFIG_CACHE"),
        .init("orbstack", "OrbStack data, which OrbStack moves itself", .yolo),
        .init("docker", "Docker Desktop data, which Docker Desktop moves itself", .yolo)
    ]

    /// Stores that need nothing but variables, for programs the launchers cannot reach.
    static let shellIDs = ["uv", "go", "pip", "bun", "gradle", "cocoapods"]

    /// Everything `apply` can point at the store.
    var settings: [String] { id == "go" ? ["GOCACHE", "GOMODCACHE"] : variables }

    /// Whether this tool made the value, for example with `tools env`. A folder that the user
    /// chose stays, also when it is on the same disk.
    func made(_ value: String, _ config: StorageConfig, _ saved: MountConfiguration?) -> Bool {
        var folders: [String] = ["Tools/" + id, "Tools/" + id + ".noindex"]
        if let chosen = saved?.toolDirectories?[id] { folders.append(chosen) }
        let roots: [String] = [config.root, saved?.rootPath ?? config.root]
        for root in roots {
            for folder in folders {
                let store: String = root + "/" + folder
                if Self.storeEndings.contains(where: { value == store + $0 }) { return true }
            }
        }
        // The same places while the disk had another name, such as "SSD 1".
        guard let saved, let relative = saved.volumeRelativePath ?? MountActions.relativePath(belowVolumes: saved.rootPath) else { return false }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts[0].isEmpty, parts[1] == "Volumes" else { return false }
        let disk = "/Volumes/" + parts[2]
        let root = relative.isEmpty ? disk : disk + "/" + relative
        return folders.contains { folder in Self.storeEndings.contains { value == root + "/" + folder + $0 } }
            && Self.isAwayOrOurs(disk, saved.volumeUUID)
    }

    /// Whether no other disk is mounted there. A folder left in /Volumes is no disk.
    private static func isAwayOrOurs(_ disk: String, _ uuid: String) -> Bool {
        guard let node = try? StorageTransfer.info(disk), let volumes = try? StorageTransfer.info("/Volumes") else { return true }
        if node.st_mode & S_IFMT == S_IFDIR && node.st_dev == volumes.st_dev { return true }
        let found = try? URL(fileURLWithPath: disk).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return found?.caseInsensitiveCompare(uuid) == .orderedSame
    }

    /// The settings that the user chose. They win over ours.
    func ownSettings(_ current: [String: String], _ config: StorageConfig) -> [String] {
        let made = madeSettings(current, config)
        let own = settings.filter { current[$0]?.isEmpty == false && !made.contains($0) }
        if id == "cocoapods", Self.hasOtherPodCache(current, home: config.home) { return settings }
        // npm reads one setting under both names.
        return id == "npm" && !own.isEmpty ? settings : own
    }

    /// Two more places where the user can choose the cache of CocoaPods. CP_CACHE_DIR would win over both.
    private static func hasOtherPodCache(_ current: [String: String], home: String) -> Bool {
        current["CP_HOME_DIR"]?.isEmpty == false || podSettingsNameCache(home: home)
    }

    static func podSettingsNameCache(home: String) -> Bool {
        let settings = try? String(contentsOfFile: home + "/.cocoapods/config.yaml", encoding: .utf8)
        return settings?.split(whereSeparator: \.isNewline).contains { $0.contains(#/^[:"']*cache_root\b/#) } == true
    }

    /// The settings among `current` that this tool made. If its configuration cannot be read,
    /// a folder on the disk that is not there counts too, because it cannot be used.
    func madeSettings(_ current: [String: String], _ config: StorageConfig) -> [String] {
        let saved = Result { try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) }
        return settings.filter { key in
            guard let value = current[key] else { return false }
            if case .failure = saved, !FileManager.default.fileExists(atPath: value) {
                // A launcher knows no root then.
                if config.root != "/" ? value.hasPrefix(config.root + "/") : value.hasPrefix("/") && !canBeMade(value) { return true }
            }
            return made(value, config, (try? saved.get()) ?? nil)
        }
    }

    /// A folder on a disk that is away: nobody can create one directly in /Volumes.
    private func canBeMade(_ path: String) -> Bool {
        var parent = path
        while parent.count > 1, access(parent, F_OK) != 0 { parent = (parent as NSString).deletingLastPathComponent }
        return access(parent, W_OK) == 0
    }

    private static let outsideHome = ".outside-home"
    private static let storeEndings: [String] = ["", "/build", "/modules", "/" + outsideHome]

    /// The product keeps the path in its own settings, so only the product can move the files.
    var ownedByProduct: Bool { id == "docker" || id == "orbstack" }

    /// By scripts/verify-tools-offline.sh, with the real tools.
    private static let testedOn27 = ["homebrew", "cargo", "uv", "go", "pip", "bun", "npm"]

    var component: Component {
        let product = id == "docker" ? "Docker Desktop" : "OrbStack"
        let offline: String = ownedByProduct
            ? "\(product) decides what happens, macos-offload only checks its setting. Quit \(product) before you unplug"
            : tier == .standard ? "launched commands warn and use the normal \(id) folder on this Mac, tools run stops"
            : "\(id) commands stop until the SSD returns"
        return Component(id: id, title: title, tier: tier, whenUnplugged: offline,
                         data: ownedByProduct ? .yours : .downloadable, testedMacOS: Self.testedOn27.contains(id) ? [27] : []) { _ in [] }
    }

    func directory(_ config: StorageConfig, _ saved: MountConfiguration?) throws -> String {
        let relative = saved?.toolDirectories?[id] ?? "Tools/" + id
        let parts = relative.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") }),
              parts.first?.lowercased() != "xcode" else {
            throw CommandError("invalid \(id) storage path", exitCode: 78)
        }
        let path = config.root + "/" + relative
        try StorageTransfer.checkPath(path, below: config.root)
        return path
    }

    func verify(_ path: String, _ config: StorageConfig) throws {
        guard let root = try StorageTransfer.info(config.root), root.st_mode & S_IFMT == S_IFDIR,
              let node = try StorageTransfer.info(path), node.st_mode & S_IFMT == S_IFDIR,
              root.st_dev == node.st_dev else {
            throw CommandError("missing or misplaced \(id) storage at \(path)", exitCode: 78)
        }
    }

    static func prepare(_ ids: [String], _ config: StorageConfig, _ saved: MountConfiguration?,
                        create: Bool, dryRun: Bool) throws -> [String] {
        var plans: [String] = []
        var paths = saved?.toolDirectories ?? [:]
        let caches: Set<String> = ["homebrew","go","pip","uv","swiftpm","bun","cocoapods"]
        func overlapsStore(_ path: String, excluding id: String) -> Bool {
            paths.contains { key, relative in
                guard key != id else { return false }
                let other = config.root + "/" + relative
                return PathMatching.same(path, other) || PathMatching.isDescendant(path, of: other)
                    || PathMatching.isDescendant(other, of: path)
            }
        }
        for tool in all where ids.contains(tool.id) {
            var path = try tool.directory(config, saved)
            // Preserve populated, adopted and previously configured paths. A new
            // cache can use Spotlight's suffix without renaming anything.
            let fresh = try create && paths[tool.id] == nil && caches.contains(tool.id)
                && StorageTransfer.info(path) == nil && !overlapsStore(path + ".noindex", excluding: tool.id)
            if fresh {
                path += ".noindex"
                try StorageTransfer.checkPath(path, below: config.root)
                paths[tool.id] = "Tools/" + tool.id + ".noindex"
            }
            guard !overlapsStore(path, excluding: tool.id) else {
                throw CommandError("overlapping storage at \(path)", exitCode: 78)
            }
            if create { plans.append("Use \(tool.id) storage at \(path)") }
            if dryRun { continue }
            let managedCache = caches.contains(tool.id) && paths[tool.id] == "Tools/" + tool.id + ".noindex"
            if create && (saved?.toolDirectories?[tool.id] == nil || managedCache) {
                guard let root = try StorageTransfer.info(config.root), root.st_mode & S_IFMT == S_IFDIR else {
                    throw CommandError("invalid storage root", exitCode: 78)
                }
                let base = config.root + "/Tools"
                for dir in [base, path] {
                    if try StorageTransfer.info(dir) == nil {
                        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false,
                                                                attributes: [.posixPermissions: 0o700])
                        if managedCache && dir == path {
                            do { try StorageTransfer.excludeFromBackup(dir) }
                            catch { plans.append("Warning: could not verify backup exclusion for \(dir)") }
                        }
                    }
                    try tool.verify(dir, config)
                }
            }
            try tool.verify(path, config)
        }
        if !dryRun, var current = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default),
           paths != (current.toolDirectories ?? [:]) {
            current.toolDirectories = paths
            try MountLifecycleFiles.write(configuration: current, config: config, fileManager: .default)
        }
        return plans
    }
}

extension MountActions {
    func toolChecks(_ given: StorageConfig) -> [DoctorCheck] {
        do {
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: .default),
                  let ids = saved.components else { return [] }
            let tools = ToolStorage.all.filter { ids.contains($0.id) }
            guard !tools.isEmpty else { return [] }
            let verified = Result { try resolvedConfig(given) }
            return tools.map { tool in
                let label = tool.id + " storage"
                do {
                    let config = try verified.get()
                    let path = try tool.directory(config, saved)
                    try tool.verify(path, config)
                    do { try tool.checkVM(path, config, saved) }
                    catch { return DoctorCheck(.warn, label, detail: describe(error)) }
                    return DoctorCheck(.pass, label, detail: path)
                } catch { return DoctorCheck(.fail, label, detail: describe(error)) }
            }
        } catch { return [DoctorCheck(.fail, "Tool selection", detail: describe(error))] }
    }
}

extension ToolStorage {
    /// These products own their disk moves. Never start a VM against an empty replacement.
    func checkVM(_ path: String, _ config: StorageConfig, _ saved: MountConfiguration) throws {
        guard ownedByProduct else { return }
        let docker = id == "docker"
        let image = docker ? "Docker.raw" : "data.img.raw"
        let message = "Configure \(title) in the product and verify \(image) at \(path) before launching"
        guard try StorageTransfer.info(VMData.settings(id, home: config.home)).map({ $0.st_mode & S_IFMT == S_IFREG }) == true,
              let location = VMData.location(id, home: config.home) else {
            throw CommandError(message, exitCode: 78)
        }
        func isStore(_ store: String) -> Bool { PathMatching.same(location, store) || PathMatching.same(location, store + "/" + image) }
        if config.root != saved.rootPath, isStore(saved.rootPath + path.dropFirst(config.root.count)) {
            let product = docker ? "Docker Desktop" : "OrbStack"
            throw CommandError("the SSD has another name now: \(config.root) instead of \(saved.rootPath), where \(product) looks for its data. "
                + "Quit \(product), eject the SSD and reconnect it", exitCode: 78)
        }
        guard isStore(path),
              let disk = try StorageTransfer.info(path + "/" + image), disk.st_mode & S_IFMT == S_IFREG,
              disk.st_size > 0 else { throw CommandError(message, exitCode: 78) }
    }

    func warnAboutHomebrewOverride(_ config: StorageConfig, path: String) {
        let env = ProcessInfo.processInfo.environment
        let xdg = [env["XDG_CONFIG_HOME"],env["HOMEBREW_XDG_CONFIG_HOME"]].compactMap { $0 }.first { !$0.isEmpty }
        let file = (xdg.map { $0 + "/homebrew" } ?? config.home + "/.homebrew") + "/brew.env"
        guard let node = try? StorageTransfer.info(file), node.st_mode & S_IFMT == S_IFREG,
              let settings = try? String(contentsOfFile: file, encoding: .utf8),
              let setting = settings.split(separator: "\n").last(where: { $0.hasPrefix("HOMEBREW_CACHE=") }),
              setting != "HOMEBREW_CACHE=" + path else { return }
        FileHandle.standardError.write(Data("macos-offload: \(file) overrides HOMEBREW_CACHE. Check brew --cache.\n".utf8))
    }

    /// Keep a tool's own file on this Mac and let the store point to it.
    private func link(_ name: String, in store: String, to file: String, always: Bool = false) throws {
        guard try StorageTransfer.info(store + "/" + name) == nil else { return }
        guard try always || (try StorageTransfer.info(file)) != nil else { return }
        // Another command can make the same link at the same time.
        guard symlink(file, store + "/" + name) == 0 || errno == EEXIST else {
            throw CommandError("cannot link \(file) into \(store): \(String(cString: strerror(errno)))")
        }
    }

    /// Only the registry and its git checkouts take space. Sign-ins and installed programs stay
    /// in ~/.cargo, where PATH finds them.
    ///
    /// Cargo reads `.cargo/config.toml` in every parent of the working folder and in its home.
    /// Below the user's home it therefore finds the usual file already, and a link in the store
    /// would apply it twice, which breaks list aliases. Elsewhere it needs the link. So there are
    /// two views of one store, with the same registry and the same lock files. Cargo resolves
    /// relative paths from the folder above the file, so with those it keeps its own home.
    private func cargoHome(_ store: String, home: String) throws -> String {
        let local = home + "/.cargo"
        try FileManager.default.createDirectory(atPath: local + "/bin", withIntermediateDirectories: true)
        func linkUserFiles(_ folder: String) throws {
            for name in ["bin", "credentials.toml", ".crates.toml", ".crates2.json"] {
                try link(name, in: folder, to: local + "/" + name, always: true)
            }
            try link("credentials", in: folder, to: local + "/credentials")
        }
        try linkUserFiles(store)
        let configs = ["config.toml", "config"]
        func hasConfig(_ folder: String) throws -> Bool { try configs.contains { try StorageTransfer.info(folder + "/" + $0) != nil } }
        let here = FileManager.default.currentDirectoryPath
        let base = realpath(home, nil).map { pointer -> String in defer { free(pointer) }; return String(cString: pointer) } ?? home
        if try !hasConfig(local) || hasConfig(store) || PathMatching.same(here, base) || PathMatching.isDescendant(here, of: base) { return store }
        if Self.cargoSettingsHaveRelativePath(home: home) { return local }
        let view = store + "/" + Self.outsideHome
        for folder in [store + "/registry", store + "/git", view] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for name in ["registry", "git", ".package-cache", ".package-cache-mutate", ".global-cache"] {
            // Relative, because the disk can come back under another path.
            try link(name, in: view, to: "../" + name, always: true)
        }
        try linkUserFiles(view)
        for name in configs { try link(name, in: view, to: local + "/" + name) }
        return view
    }

    /// Then cargo outside the home keeps using ~/.cargo.
    static func cargoSettingsHaveRelativePath(home: String) -> Bool {
        ["config.toml", "config"].contains { name in
            (try? String(contentsOfFile: home + "/.cargo/" + name, encoding: .utf8)).map(hasRelativePath) == true
        }
    }

    /// Not a full reader of these files. Every relative path counts, except where it is known to
    /// be something else. A wrong yes only costs space on this Mac.
    static func hasRelativePath(_ settings: String) -> Bool {
        var table = ""
        let lines = settings.split(whereSeparator: \.isNewline).map { $0.drop(while: \.isWhitespace) }.filter { line in
            if line.hasPrefix("[") { table = line.filter { !$0.isWhitespace } }
            // Commands, which Cargo runs in the working folder.
            return !line.hasPrefix("#") && !table.hasPrefix("[alias]") && !line.hasPrefix("alias.")
        }
        // These hold a path also when it has no slash, unless the value is one full path.
        return lines.joined(separator: "\n").contains(#/(?:^|[^A-Za-z0-9_-])(target-dir|build-dir|directory|local-registry|path|lockfile-path|dep-info-basedir|paths|include|cainfo|proxy-cainfo)["']?\s*=(?!\s*["']\/)/#)
            || lines.contains { $0.contains(#/(?:^|[^A-Za-z0-9_-])relative["']?\s*=\s*true/#) }
            || lines.flatMap { $0.matches(of: #/"([^"]*)"|'([^']*)'/#) }.contains { match in
                let value: Substring = match.output.1 ?? match.output.2 ?? ""
                return isRelativePath(value)
            }
    }

    private static func isRelativePath(_ value: Substring) -> Bool {
        if value.hasPrefix("/") { return false }
        if value.hasSuffix(".json") { return true }
        // Not compiler options such as link-arg=/full/path or web addresses.
        return value.contains("/") && !value.hasPrefix("-") && !value.contains("=/") && !value.contains("://")
    }

    func apply(_ path: String, home: String, command: inout [String], env: inout [String:String]) throws {
        for variable in variables { env[variable] = path }
        let name = (command[0] as NSString).lastPathComponent
        let args = command.dropFirst().prefix(while: { $0 != "--" })
        func has(_ option: String) -> Bool { args.contains { $0 == option || $0.hasPrefix(option + "=") } }
        switch id {
        case "cargo": env["CARGO_HOME"] = try cargoHome(path, home: home)
        case "gradle":
            for file in ["gradle.properties", "init.gradle", "init.gradle.kts", "init.d"] { try link(file, in: path, to: home + "/.gradle/" + file) }
        case "uv": if ProcessInfo.processInfo.environment["UV_LINK_MODE"] == nil { env["UV_LINK_MODE"] = "copy" } // clones cannot cross disks
        case "go":
            env["GOCACHE"] = path + "/build"
            env["GOMODCACHE"] = path + "/modules"
        case "swiftpm":
            guard name == "swift", let action = args.first, ["build","test","run","package"].contains(action) else {
                throw CommandError("use swift build, test, run or package for swiftpm", exitCode: 64)
            }
            if !has("--cache-path") { command.insert(contentsOf: ["--cache-path",path], at: 2) }
        default: break
        }
    }
}

extension MountActions {
    public func runTools(_ ids: [String], command: [String], config given: StorageConfig, shim: Bool) throws -> Never {
        let tools = ToolStorage.all.filter { ids.contains($0.id) }
        let current = ProcessInfo.processInfo.environment
        // Everything but these commands runs exactly as typed and never looks at the disk.
        if shim, ids == ["swiftpm"], !command.isEmpty, !["build", "test", "run", "package"].contains(command.dropFirst().first) {
            try WrapperRunner().exec(command[0], arguments: Array(command.dropFirst()), environment: [:])
        }
        guard !command.isEmpty, !ids.isEmpty, tools.count == ids.count else {
            throw CommandError("unknown or repeated tool component", exitCode: 64)
        }
        // Your own settings win, unless tools env made them. With nothing left to set, the disk is not needed.
        let own = shim ? tools[0].ownSettings(current, given) : []
        let brew = shim && ids == ["homebrew"] ? HomebrewSettings(config: given) : nil
        // The settings file would win over the shell.
        if let brew, brew.isChosen(current, made: own.isEmpty) { try? brew.keepChoice() }
        if !own.isEmpty, Set(own) == Set(tools[0].settings) {
            try WrapperRunner().exec(command[0], arguments: Array(command.dropFirst()), environment: [:],
                                     removing: tools[0].madeSettings(current, given))
        }
        var env: [String:String] = [:]
        var args = command
        func prepare() throws {
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: .default),
                  Set(ids).isSubset(of: saved.components ?? []) else {
                if shim { return }
                throw CommandError("install the requested components first: \(ids.joined(separator: ","))", exitCode: 78)
            }
            try MountOperation.requireClear(given)
            let config = try shim && isSavedRoot(given, saved) ? given : resolvedConfig(given)
            for tool in tools {
                let path = try tool.directory(config, saved)
                try tool.verify(path, config)
                try tool.checkVM(path, config, saved)
                if tool.id == "orbstack", let problem = VMData.orbStackProblem(home: config.home) {
                    FileHandle.standardError.write(Data("macos-offload: warning: \(problem.detail)\n".utf8))
                }
                if tool.id == "homebrew" { tool.warnAboutHomebrewOverride(config, path: path) }
                try tool.apply(path, home: config.home, command: &args, env: &env)
                for child in env.values where child.hasPrefix(path + "/") {
                    try StorageTransfer.checkPath(child, below: path)
                    if try StorageTransfer.info(child) != nil { try tool.verify(child, config) }
                }
            }
        }
        var unset: [String] = []
        do {
            try prepare()
            for key in own { env[key] = nil }
        } catch {
            if shim, tools.allSatisfy({ $0.tier == .standard }) {
                // Everything in these stores can be made again, and brew may be what reinstalls
                // or repairs this tool. Never stop a build over them.
                let name = ids == ["homebrew"] ? "Homebrew" : ids.joined(separator: ",")
                // An agent that was killed can have left it.
                try? brew?.set(nil)
                let (isAway, reason) = storageProblem(error, config: given)
                let line = isAway
                    ? "SSD offline, \(name) is using normal cache"
                    : "\(name) is using normal cache: \(reason). Run macos-offload mounts status"
                FileHandle.standardError.write(Data("macos-offload: \(line)\n".utf8))
                (args, env) = (command, [:])
                unset = tools.flatMap { $0.madeSettings(current, given) }
            } else if let error = error as? CommandError, error.exitCode == 69 {
                let (isAway, reason) = storageProblem(error, config: given)
                let name = ids.joined(separator: ",")
                throw CommandError(isAway || reason.contains("locked") ? "\(name) offline: \(reason)"
                    : "\(name) cannot use the SSD: \(reason). Run macos-offload mounts status", exitCode: 69)
            } else {
                throw error
            }
        }
        // A launcher passes a full path. env would take one that contains "=" for a variable.
        if shim { try WrapperRunner().exec(args[0], arguments: Array(args.dropFirst()), environment: env, removing: unset) }
        try WrapperRunner().exec("/usr/bin/env", arguments: ["--"] + args, environment: env)
    }

    /// Whether the disk is not connected, and the reason in words. A disk can also be there without
    /// its folder.
    func storageProblem(_ error: Error, config: StorageConfig) -> (isAway: Bool, reason: String) {
        let reason = describe(error)
        guard reason.hasPrefix(Self.rootUnavailable), !reason.hasPrefix(Self.lockedVolume) else { return (false, reason) }
        guard offlineCheck(error, config: config) == nil else { return (true, reason) }
        return (false, reason.replacingOccurrences(of: Self.rootUnavailable + ":", with: "the SSD is connected, but this folder is missing:"))
    }

    /// The usual case, without the time that diskutil needs. Anything else gets the full check.
    func isSavedRoot(_ config: StorageConfig, _ saved: MountConfiguration) throws -> Bool {
        guard config.root == saved.rootPath,
              let uuid = try? URL(fileURLWithPath: config.root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else { return false }
        return uuid.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame
    }

    /// Shell lines for programs that no launcher can reach, such as pip in a virtual
    /// environment and ./gradlew. Without the disk they remove what an earlier call set.
    public func toolEnvironment(config given: StorageConfig) -> (lines: [String], warning: String?) {
        let tools = ToolStorage.all.filter { ToolStorage.shellIDs.contains($0.id) }
        let current = ProcessInfo.processInfo.environment
        let ours = Set(tools.flatMap { $0.madeSettings(current, given) })
        let own = Set(tools.flatMap { $0.ownSettings(current, given) })
        func isOurs(_ key: String) -> Bool { ours.contains(key) }
        do {
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: .default) else { return ([], nil) }
            try MountOperation.requireClear(given)
            let config = try isSavedRoot(given, saved) ? given : resolvedConfig(given)
            var env: [String:String] = [:]
            for tool in tools where saved.components?.contains(tool.id) == true {
                let path = try tool.directory(config, saved)
                try tool.verify(path, config)
                var command = [tool.id]
                try tool.apply(path, home: config.home, command: &command, env: &env)
            }
            let unset: [String] = own.filter(isOurs).sorted().map { "unset \($0)" }
            let keys: [String] = env.keys.filter { !own.contains($0) }.sorted()
            let export: [String] = keys.map { "export \($0)=\((env[$0] ?? "").shellQuoted)" }
            return (unset + export, nil)
        } catch {
            return (tools.flatMap(\.settings).filter(isOurs).map { "unset \($0)" },
                    "tool storage unavailable, using the normal caches: \(describe(error))")
        }
    }

    public func transferTool(_ id: String, action: String, path: String, config given: StorageConfig,
                             dryRun: Bool) throws -> String {
        func work() throws -> String {
            try MountOperation.requireClear(given)
            guard let tool = ToolStorage.all.first(where: { $0.id == id }),
                  var saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: .default),
                  saved.components?.contains(id) == true else { throw CommandError("install \(id) first", exitCode: 78) }
            let config = try resolvedConfig(given)
            let current = try tool.directory(config, saved)
            let requested = URL(fileURLWithPath: path).standardizedFileURL.path
            let exporting = action == "export"
            guard ["adopt","import","export"].contains(action) else { throw CommandError("invalid transfer") }
            if tool.ownedByProduct {
                try EjectPreparation(runner: runner).requireStoppedVMs([id])
                guard action == "adopt" else { throw CommandError("use the product to move virtual disks, then adopt the folder", exitCode: 78) }
            }
            let layout = action == "import" ? CacheLayout.all[id] : nil
            if layout == nil, !exporting && !PathMatching.same(requested, current), try StorageTransfer.info(current) != nil,
               try !StorageTransfer.entries(current).isEmpty {
                throw CommandError("refusing to replace occupied \(id) storage", exitCode: 78)
            }
            let source = exporting ? current : requested
            guard let node = try StorageTransfer.info(source), node.st_mode & S_IFMT == S_IFDIR else {
                throw CommandError("expected an existing directory: \(source)", exitCode: 78)
            }
            if let layout {
                let parts = try CacheLayout.parts(layout, in: source, tool: id, home: config.home)
                return try importCaches(parts, from: source, of: tool, to: current, config: config, dryRun: dryRun)
            }
            let target: String
            if action == "adopt" {
                guard requested.hasPrefix(config.root + "/") else { throw CommandError("adopt a directory under \(config.root)") }
                target = requested
            } else {
                target = exporting ? requested : config.root + "/Tools/" + id + "-" + UUID().uuidString
            }
            if !exporting {
                let relative = String(target.dropFirst(config.root.count + 1))
                var directories = saved.toolDirectories ?? [:]
                directories[id] = relative
                saved.toolDirectories = directories
                _ = try tool.directory(config, saved)
                for other in ToolStorage.all where other.id != id && saved.components?.contains(other.id) == true {
                    let dir = try other.directory(config, saved)
                    guard !PathMatching.same(dir,target), !PathMatching.isDescendant(dir, of: target),
                          !PathMatching.isDescendant(target, of: dir) else { throw CommandError("overlapping storage with \(other.id)") }
                }
            }
            let plan: String
            if action == "adopt" {
                try tool.verify(target, config)
                try tool.checkVM(target, config, saved)
                let warning = id == "orbstack" ? VMData.orbStackProblem(home: config.home).map { "\nWarning: " + $0.detail } : nil
                plan = "Use existing \(id) directory at \(target)" + (warning ?? "")
            } else {
                let parent = (target as NSString).deletingLastPathComponent
                guard try StorageTransfer.info(target) == nil, !PathMatching.isDescendant(target, of: source),
                      let dir = try StorageTransfer.info(parent), dir.st_mode & S_IFMT == S_IFDIR else {
                    throw CommandError("expected an unused destination outside the source: \(target)", exitCode: 78)
                }
                let base = ["/tmp", "/var"].first { parent.hasPrefix($0 + "/") } ?? "/"
                try StorageTransfer.checkPath(parent, below: base)
                let size = try StorageTransfer.measure(source)
                try StorageTransfer.checkSpace(needed: size.bytes,
                                               available: SpaceReserve.volumeFreeBytes(at: parent), path: parent)
                plan = (["Copy and verify \(source) at \(target), keeping the source"]
                    + StorageTransfer.skipNote(size.skipped, in: id)).joined(separator: "\n")
                if !dryRun {
                    let stage = parent + "/.offload-" + UUID().uuidString
                    try FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    do {
                        try StorageTransfer.copy(source, to: stage)
                        guard try resolvedConfig(given) == config else { throw CommandError("volume changed") }
                        try StorageTransfer.renameExclusive(stage, target)
                    } catch { throw CommandError("\(describe(error)). Check retained staging directory \(stage)") }
                }
            }
            if !exporting && !dryRun {
                try tool.verify(target, config)
                try MountLifecycleFiles.write(configuration: saved, config: given, fileManager: .default)
            }
            return plan
        }
        return try dryRun ? work() : MountLifecycleFiles.withLock(config: given, fileManager: .default, operation: work)
    }
}
