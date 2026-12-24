import Darwin
import Foundation

/// Per-process settings and product-owned stores. No image is mounted over a tool's home.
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
        .init("npm", "npm and npx cache", .yolo, "npm_config_cache", "NPM_CONFIG_CACHE"),
        .init("pnpm", "pnpm store", .yolo),
        .init("rustup", "Rust toolchains", .yolo, "RUSTUP_HOME"),
        .init("uv-python", "uv managed Pythons", .yolo, "UV_PYTHON_INSTALL_DIR"),
        .init("mise", "mise runtime data", .yolo, "MISE_DATA_DIR"),
        .init("nvm", "nvm directory", .yolo, "NVM_DIR"),
        .init("android-sdk", "Android SDK", .yolo, "ANDROID_HOME", "ANDROID_SDK_ROOT"),
        .init("android-avd", "Android virtual devices", .yolo, "ANDROID_AVD_HOME"),
        .init("playwright", "Playwright browsers", .yolo, "PLAYWRIGHT_BROWSERS_PATH"),
        .init("orbstack", "OrbStack data directory", .yolo),
        .init("ollama", "Ollama server models", .yolo, "OLLAMA_MODELS"),
        .init("huggingface", "Hugging Face model caches", .yolo),
        .init("docker", "Docker Desktop disk location", .yolo),
        .init("colima", "Colima home", .yolo, "COLIMA_HOME"),
        .init("jetbrains", "JetBrains IDE system directory", .yolo)
    ]

    var component: Component {
        let offline = id == "homebrew" ? "brew uses its normal cache" :
            "managed \(id) commands stop until the SSD returns"
        return Component(id: id, title: title, tier: tier, whenUnplugged: offline) { _ in [] }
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
        let caches: Set<String> = ["homebrew","go","pip","uv","swiftpm","bun"]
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
                            var url = URL(fileURLWithPath: dir)
                            var values = URLResourceValues()
                            values.isExcludedFromBackup = true
                            do {
                                try url.setResourceValues(values)
                                guard try URL(fileURLWithPath: dir).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
                                else { throw CommandError("backup exclusion was not set") }
                            } catch { plans.append("Warning: could not verify backup exclusion for \(dir)") }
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
                    do { try tool.checkVM(path, config) }
                    catch { return DoctorCheck(.warn, label, detail: describe(error)) }
                    return DoctorCheck(.pass, label, detail: path)
                } catch { return DoctorCheck(.fail, label, detail: describe(error)) }
            }
        } catch { return [DoctorCheck(.fail, "Tool selection", detail: describe(error))] }
    }
}

extension ToolStorage {
    /// These products own their disk moves. Never start a VM against an empty replacement.
    func checkVM(_ path: String, _ config: StorageConfig) throws {
        guard id == "docker" || id == "orbstack" else { return }
        let docker = id == "docker"
        let file = config.home + (docker ? "/Library/Group Containers/group.com.docker/settings-store.json" : "/.orbstack/vmconfig.json")
        let key = docker ? "diskImageLocation" : "data_dir"
        let image = docker ? "Docker.raw" : "data.img.raw"
        let message = "Configure \(title) in the product and verify \(image) at \(path) before launching"
        guard try StorageTransfer.info(file).map({ $0.st_mode & S_IFMT == S_IFREG }) == true,
              let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [String:Any],
              let location = settings[key] as? String ?? (docker ? settings["dataFolder"] as? String : nil),
              PathMatching.same(location, path) || PathMatching.same(location, path + "/" + image),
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

    func apply(_ path: String, command: inout [String], env: inout [String:String]) throws {
        for variable in variables { env[variable] = path }
        let name = (command[0] as NSString).lastPathComponent
        let args = command.dropFirst().prefix(while: { $0 != "--" })
        func has(_ option: String) -> Bool { args.contains { $0 == option || $0.hasPrefix(option + "=") } }
        switch id {
        case "go":
            env["GOCACHE"] = path + "/build"
            env["GOMODCACHE"] = path + "/modules"
        case "huggingface":
            env["HF_HUB_CACHE"] = path + "/hub"
            env["HF_XET_CACHE"] = path + "/xet"
            env["HF_ASSETS_CACHE"] = path + "/assets"
        case "rustup": env["RUSTUP_AUTO_INSTALL"] = "0"
        case "uv-python": env["UV_PYTHON_DOWNLOADS"] = "never"
        case "mise": env["MISE_AUTO_INSTALL"] = "false"
        case "swiftpm":
            guard name == "swift", let action = args.first, ["build","test","run","package"].contains(action) else {
                throw CommandError("use swift build, test, run or package for swiftpm", exitCode: 64)
            }
            if !has("--cache-path") { command.insert(contentsOf: ["--cache-path",path], at: 2) }
        case "pnpm":
            guard name == "pnpm" else { throw CommandError("expected pnpm command", exitCode: 64) }
            if !has("--store-dir") { command.insert(contentsOf: ["--store-dir",path], at: 1) }
        case "nvm" where command[0] == "nvm":
            guard let script = try StorageTransfer.info(path + "/nvm.sh"), script.st_mode & S_IFMT == S_IFREG else {
                throw CommandError("adopt an nvm installation containing nvm.sh first", exitCode: 78)
            }
            command = ["/bin/bash","--noprofile","--norc","-c",
                       #". "$NVM_DIR/nvm.sh" --no-use && nvm "$@""#, "nvm"] + command.dropFirst()
        case "jetbrains":
            if !has("-Didea.system.path") {
                guard !["",".","..","/"].contains(name) else { throw CommandError("expected an IDE executable") }
                let system = path + "/" + name
                try StorageTransfer.checkPath(system, below: path)
                command.insert("-Didea.system.path=" + system, at: 1)
            }
        default: break
        }
    }
}

extension MountActions {
    public func runTools(_ ids: [String], command: [String], config given: StorageConfig, shim: Bool) throws -> Never {
        let tools = ToolStorage.all.filter { ids.contains($0.id) }
        guard !command.isEmpty, !ids.isEmpty, tools.count == ids.count else {
            throw CommandError("unknown or repeated tool component", exitCode: 64)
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
            let config = try resolvedConfig(given)
            for tool in tools {
                let path = try tool.directory(config, saved)
                try tool.verify(path, config)
                try tool.checkVM(path, config)
                if tool.id == "homebrew" { tool.warnAboutHomebrewOverride(config, path: path) }
                try tool.apply(path, command: &args, env: &env)
                for child in env.values where child.hasPrefix(path + "/") {
                    try StorageTransfer.checkPath(child, below: path)
                    if try StorageTransfer.info(child) != nil { try tool.verify(child, config) }
                }
            }
        }
        do {
            try prepare()
        } catch {
            if shim && ids == ["homebrew"] {
                // brew may be what reinstalls or repairs this tool. Never stop it.
                FileHandle.standardError.write(Data("macos-offload: Homebrew storage unavailable, using normal cache\n".utf8))
                (args, env) = (command, [:])
            } else if let error = error as? CommandError, error.exitCode == 69 {
                throw CommandError("\(ids.joined(separator: ",")) offline: \(error.message)", exitCode: 69)
            } else {
                throw error
            }
        }
        try WrapperRunner().exec("/usr/bin/env", arguments: ["--"] + args, environment: env)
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
            if ["orbstack","docker","colima","android-avd"].contains(id) {
                try EjectPreparation(runner: runner).requireStoppedVMs([id])
                guard action == "adopt" else { throw CommandError("use the product to move virtual disks, then adopt the folder", exitCode: 78) }
            }
            if !exporting && !PathMatching.same(requested, current), try StorageTransfer.info(current) != nil,
               try !StorageTransfer.entries(current).isEmpty {
                throw CommandError("refusing to replace occupied \(id) storage", exitCode: 78)
            }
            let source = exporting ? current : requested
            guard let node = try StorageTransfer.info(source), node.st_mode & S_IFMT == S_IFDIR else {
                throw CommandError("expected an existing directory: \(source)", exitCode: 78)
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
                try tool.checkVM(target, config)
                plan = "Use existing \(id) directory at \(target)"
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
