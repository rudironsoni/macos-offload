import Darwin
import Foundation

/// One command from an empty SSD to a working install. It only plans and asks. The install
/// itself is the same as `repair --migrate --install-shims --load`.
public struct Setup {
    public struct Disk: Equatable, Sendable { public let path: String; public let free: Int64 }

    public struct Options: Sendable {
        public var toolPath: String
        /// Optional components. Nil means ask.
        public var add: [String]?
        public var cleanCaches: Bool?
        public var shell: Bool?
        public var load = true
        public var dryRun = false
        public var yes = false
        public init(toolPath: String) { self.toolPath = toolPath }
    }

    /// The optional components that need nothing else from the user.
    static let optional = ["rustup", "jetbrains", "npm"]

    let runner: CommandRunning
    /// Asks a question and returns the answer. Nil at the end of the input.
    let ask: (String) -> String?
    let say: (String) -> Void

    public init(runner: CommandRunning = SystemCommandRunner(), ask: @escaping (String) -> String?, say: @escaping (String) -> Void) {
        self.runner = runner
        self.ask = ask
        self.say = say
    }

    // MARK: - the disk

    /// External APFS volumes that can be written to. Disk images are left out.
    func disks() throws -> [Disk] {
        let keys: Set<URLResourceKey> = [.volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        return volumes.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.volumeIsLocal == true, values.volumeIsReadOnly == false,
                  values.volumeIsRootFileSystem == false, let result = try? runner.run("/usr/sbin/diskutil", arguments: ["info", "-plist", url.path], environment: [:]),
                  result.succeeded else { return nil }
            return Self.disk(url.path, plist: Data(result.stdout.utf8))
        }
    }

    static func disk(_ path: String, plist: Data) -> Disk? {
        guard let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              info["Internal"] as? Bool == false, info["FilesystemType"] as? String == "apfs", info["WritableVolume"] as? Bool != false,
              info["BusProtocol"] as? String != "Disk Image" else { return nil }
        return Disk(path: path, free: (try? SpaceReserve.volumeFreeBytes(at: path)) ?? 0)
    }

    /// Never picks a disk by itself: the user names it, or confirms it.
    public func chooseRoot(home: String, explicit: String?, interactive: Bool) throws -> String {
        if let root = try? RootResolver.resolveRoot(explicitRoot: explicit, home: home, runner: runner) { return root }
        // A damaged configuration is an error, not a first install.
        _ = try MountLifecycleFiles.loadConfiguration(config: StorageConfig(root: "/", home: home), fileManager: .default)
        return try choose(from: disks(), interactive: interactive)
    }

    func choose(from disks: [Disk], interactive: Bool) throws -> String {
        guard !disks.isEmpty else {
            throw CommandError("No external APFS disk found. Connect the SSD. If it has another format, erase it as APFS in Disk Utility, which deletes everything on it.", exitCode: 69)
        }
        let list = disks.enumerated().map { "  \($0 + 1). \($1.path) (\(DiskUsage.text($1.free)) free)" }
        guard interactive else {
            throw CommandError((["Name the disk with --root. Found:"] + list).joined(separator: "\n"), exitCode: 64)
        }
        if disks.count == 1 {
            guard yes("Use \(disks[0].path) (\(DiskUsage.text(disks[0].free)) free)?", otherwise: true) else { throw Self.stopped }
            return disks[0].path
        }
        list.forEach(say)
        guard let answer = ask("Which disk? [1-\(disks.count)] "), let number = Int(answer.trimmingCharacters(in: .whitespaces)),
              disks.indices.contains(number - 1) else { throw Self.stopped }
        return disks[number - 1].path
    }

    private static let stopped = CommandError("Stopped. Nothing was changed.", exitCode: 1)

    private func yes(_ question: String, otherwise: Bool) -> Bool {
        guard let answer = ask(question + (otherwise ? " [Y/n] " : " [y/N] "))?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return answer.isEmpty ? otherwise : ["y", "yes"].contains(answer)
    }

    // MARK: - the plan

    struct Usage {
        let id: String
        let title: String
        let bytes: Int64
        /// False for a cache that starts empty on the disk. Its old files are only deleted.
        let moves: Bool
    }

    static func usage(_ ids: [String], config: StorageConfig) -> [Usage] {
        ids.compactMap { id in
            guard let component = Components.component(id) else { return nil }
            let mounts = component.mounts(config: config).map(\.mountPoint)
            let paths = id == "npm" ? [config.home + "/.npm/_cacache"] : mounts
            guard !paths.isEmpty else { return nil }
            // A folder that is already on the disk uses no space here.
            let local = paths.filter { path in
                guard let node = try? StorageTransfer.info(path), let home = try? StorageTransfer.info(config.home) else { return false }
                return node.st_dev == home.st_dev
            }
            return Usage(id: id, title: component.title, bytes: local.reduce(0) { $0 + DiskUsage.bytes($1) }, moves: !mounts.isEmpty)
        }
    }

    private static func row(_ title: String, _ bytes: Int64) -> String {
        "  " + title.padding(toLength: max(44, title.count), withPad: " ", startingAt: 0) + " " + DiskUsage.text(bytes)
    }

    /// OrbStack and Docker move their own disks. Copying one behind their back can break it.
    static func productAdvice(home: String) -> [String] {
        [("OrbStack", home + "/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data", "OrbStack > Settings > Storage > Data location"),
         ("Docker Desktop", home + "/Library/Containers/com.docker.docker/Data/vms", "Docker Desktop > Settings > Resources > Advanced > Disk image location")]
            .compactMap { name, path, place in
                let bytes = DiskUsage.bytes(path)
                return bytes < 100_000_000 ? nil
                    : "\(name) uses \(DiskUsage.text(bytes)). It moves its own data: \(place). Quit it before you unplug the SSD."
            }
    }

    // MARK: - run

    public func run(config: StorageConfig, options: Options) throws {
        let actions = MountActions(runner: runner)
        let interactive = !options.yes && !options.dryRun
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default)
        if let saved, !PathMatching.same(saved.rootPath, config.root),
           try !(actions.relocatedRoot(saved: saved).map { PathMatching.same($0, config.root) } ?? false) {
            throw CommandError("This Mac already uses \(saved.rootPath). To change to \(config.root), first move everything back with macos-offload mounts restore --unload, then run setup again.", exitCode: 78)
        }
        // The disk can have another name than at the first setup.
        let root = saved == nil ? config.root : try actions.resolvedConfig(config).root
        guard FileManager.default.fileExists(atPath: root) else {
            throw CommandError("\(root) is not connected", exitCode: 69)
        }
        try StorageTransfer.checkAPFS(root)
        // A conflict in ~/.local/bin must show now, not after hours of copying.
        var shims = true
        var shimWarning: String?
        do { _ = try StorageActions(runner: runner).installShims(config: config, toolPath: options.toolPath, dryRun: true) } catch {
            shims = false
            shimWarning = "Warning: could not set up the xcrun, simctl and xcodebuild wrappers. \(actions.describe(error)). Everything else works. To add them later, resolve this and run macos-offload repair --install-shims"
        }
        let installed = try saved.map { try Components.installedIDs(saved: $0) } ?? []
        let base = installed.isEmpty ? try Components.select(.none) : installed
        let extra = Self.usage(Self.optional.filter { !installed.contains($0) }, config: config).filter { $0.bytes >= 50_000_000 }
        let missing = Components.all.filter { $0.tier == .standard && !base.contains($0.id) }.map(\.id)
        let moving = Self.usage(base, config: config)

        say("SSD: \(root) (\(DiskUsage.text((try? SpaceReserve.volumeFreeBytes(at: root)) ?? 0)) free)")
        if let shimWarning { say(shimWarning) }
        say(installed.isEmpty ? "These folders move to the SSD:" : "Already set up. Folders on this Mac that belong on the SSD:")
        moving.forEach { say(Self.row($0.title, $0.bytes)) }
        let caches = OldCaches(config: config, actions: actions)
        let old = caches.find(base)
        if !old.isEmpty {
            say("New downloads and caches go to the SSD. These old ones can be deleted:")
            old.forEach { say(Self.row($0.path.replacingOccurrences(of: config.home, with: "~"), $0.bytes)) }
        }
        if !missing.isEmpty {
            say("Not on the SSD yet: \(missing.joined(separator: ", "))")
            Self.usage(missing, config: config).filter { $0.bytes > 0 }.forEach { say(Self.row($0.title, $0.bytes)) }
        }
        if !extra.isEmpty {
            say("Optional. These tools stop working while the SSD is unplugged:")
            extra.forEach { say(Self.row("\($0.title) (\($0.id))", $0.bytes)) }
        }
        Self.productAdvice(home: config.home).forEach(say)

        var added = options.add ?? []
        let unknown = added.filter { !(Self.optional + missing + installed).contains($0) }
        guard unknown.isEmpty else {
            throw CommandError("--add accepts \((Self.optional + missing).joined(separator: ", ")). For \(unknown.joined(separator: ", ")) use mounts install --profile yolo --only", exitCode: 64)
        }
        if options.add == nil, interactive {
            if !missing.isEmpty, yes("Add everything that is not on the SSD yet?", otherwise: true) { added = missing }
            added += extra.filter { item in
                yes(item.moves ? "Also move \(item.title) (\(DiskUsage.text(item.bytes)))?"
                    : "Also use the SSD for the \(item.title)? It starts empty there. You can then delete the old \(DiskUsage.text(item.bytes)).", otherwise: false)
            }.map(\.id)
        } else if options.add == nil, !missing.isEmpty {
            say("To add them: macos-offload setup --add \(missing.joined(separator: ","))")
        }
        added.removeAll(where: installed.contains)
        let deletable = caches.find(base + added)
        let size = DiskUsage.text(deletable.reduce(0) { $0 + $1.bytes })
        var clean = options.cleanCaches ?? false
        if options.cleanCaches == nil, interactive, !deletable.isEmpty {
            clean = yes("Delete the old caches (\(size)) when everything is on the SSD?", otherwise: false)
        }
        let settings = ShellSettings(config: config, folder: ShellSettings.folder(config: config, runner: runner))
        let file = settings.file.replacingOccurrences(of: config.home + "/", with: "~/")
        var shell = options.shell ?? false
        if options.shell == nil, interactive {
            shell = yes("Add ~/.local/bin and the tool settings to \(file), so that new terminals use the SSD?", otherwise: true)
        }
        if interactive {
            say("Files are copied, checked and kept as a backup on the SSD. Quit Xcode, Simulator and running builds first.")
            guard yes("Start?", otherwise: true) else { throw Self.stopped }
        }

        if !options.dryRun {
            let bytes = Self.usage(base + added, config: config).filter(\.moves).reduce(0) { $0 + $1.bytes }
            if bytes >= 100_000_000 { say("Moving \(DiskUsage.text(bytes)). Every file is copied and compared, so this can take many minutes. Keep the SSD connected.") }
        }
        var request = added.isEmpty ? ComponentRequest.none : ComponentRequest(profile: .yolo, only: base + added)
        request.implied = base + missing
        let plan = try actions.install(config: config, toolPath: options.toolPath, scope: .user, load: options.load && !options.dryRun,
                                       dryRun: options.dryRun, components: request, localData: .migrate) {
            guard shims else { return [] }
            return try StorageActions(runner: runner).installShims(config: config, toolPath: options.toolPath, dryRun: options.dryRun)
        }
        ActionLogFormatter.messages(for: plan).forEach { say("==> " + $0) }
        if clean {
            if options.dryRun {
                try deletable.forEach { folder in
                    let what = "\(folder.id) cache at \(folder.path) (\(DiskUsage.text(folder.bytes)))"
                    say("==> " + (try caches.reasonToKeep(folder).map { "Keep the \(what): \($0)" } ?? "Delete the old " + what))
                }
            }
            else { try caches.clean(dryRun: false).forEach { say("==> " + $0) } }
        } else if !deletable.isEmpty {
            say("To delete the old caches (\(size)): macos-offload tools clean")
        }
        if shell, !options.dryRun {
            do { try settings.install(options.toolPath); say("==> Add the macos-offload block to \(file)") }
            catch {
                say("Could not edit \(file): \(actions.describe(error)). Add these lines yourself:")
                say(ShellSettings.lines(options.toolPath, root: config.root))
            }
        } else if shell { say("==> Add a macos-offload block to \(file)") }
        guard !options.dryRun else { say("Nothing was changed. Run it again without --dry-run."); return }

        let report = actions.status(config: config, scope: .user)
        // Without the agent, only its own check can fail.
        let failures = report.checks.filter { $0.status == .fail && (options.load || !$0.label.localizedCaseInsensitiveContains("agent")) }
        guard failures.isEmpty else {
            throw CommandError((["Setup finished, but these checks failed:"] + failures.map { "  " + $0.humanLine }).joined(separator: "\n"), exitCode: 1)
        }
        say("Ready. Open a new terminal. Before you unplug the SSD, run: macos-offload eject")
    }
}
