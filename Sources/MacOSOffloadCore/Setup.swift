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
        /// Components that stay on this Mac, now and in later runs.
        public var except: [String] = []
        public var cleanCaches: Bool?
        public var shell: Bool?
        public var load = true
        public var dryRun = false
        public var yes = false
        public init(toolPath: String) { self.toolPath = toolPath }
    }


    let runner: CommandRunning
    /// Asks a question and returns the answer. Nil at the end of the input.
    let ask: (String) -> String?
    let say: (String) -> Void
    var actions: MountActions?
    var applications = "/Applications"
    /// For all Xcodes together. One has hundreds of thousands of files, and some Macs have many.
    var measuringTime: Duration = .seconds(10)
    var runtimeFolders = SimulatorRuntimeSpace.systemFolders
    public var reporter: StepReporter?
    /// Called before the first change.
    public var onStart: (() -> Void)?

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
        /// The disk has files of an earlier install, which are used again.
        var held = false
        var severalNames = false
    }

    static func usage(_ ids: [String], config: StorageConfig) -> [Usage] {
        ids.compactMap { id in
            guard let component = Components.component(id) else { return nil }
            let mounts = component.mounts(config: config).map(\.mountPoint)
            let paths = id == "npm" && mounts.isEmpty ? [config.home + "/.npm/_cacache"] : mounts
            guard !paths.isEmpty else { return nil }
            // A folder that is already on the disk uses no space here.
            let local = paths.filter { path in
                guard let node = try? StorageTransfer.info(path), let home = try? StorageTransfer.info(config.home) else { return false }
                return node.st_dev == home.st_dev
            }
            let sizes = local.map { DiskUsage.measure($0) }
            return Usage(id: id, title: component.title, bytes: sizes.reduce(0) { $0 + $1.bytes }, moves: !mounts.isEmpty,
                         severalNames: sizes.contains(where: \.severalNames))
        }
    }

    static func row(_ title: String, _ bytes: Int64) -> String {
        "  " + title.padding(toLength: max(44, title.count), withPad: " ", startingAt: 0) + " " + DiskUsage.text(bytes)
    }

    /// Components whose folder is a link that the user made, often to another place on the SSD.
    static func ownLinks(_ ids: [String], config: StorageConfig) -> [Component] {
        Components.all.filter { component in
            ids.contains(component.id) && component.mounts(config: config).contains { mount in
                (try? StorageTransfer.info(mount.mountPoint)).flatMap { $0 }.map { $0.st_mode & S_IFMT == S_IFLNK } == true
            }
        }
    }

    /// OrbStack and Docker move their own disks. Copying one behind their back can break it.
    /// The steps end in `tools adopt`, which checks that the product really uses the SSD.
    static func productAdvice(home: String, root: String, installed: [String]) -> [String] {
        [("orbstack", "OrbStack", home + "/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data", "OrbStack > Settings > Storage > Data location", "data.img.raw"),
         ("docker", "Docker", home + "/Library/Containers/com.docker.docker/Data/vms", "Docker Desktop > Settings > Resources > Advanced > Disk image location", "Docker.raw")]
            .flatMap { id, name, path, place, image -> [String] in
                let bytes = DiskUsage.bytes(path)
                guard bytes >= 100_000_000 else { return [] }
                let folder = root + "/" + name
                let steps = (installed.contains(id) ? [] : ["macos-offload mounts install --profile yolo --only \(id)"])
                    + ["In \(place), choose \(folder)",
                       "Quit \(name). Then run macos-offload tools adopt \(id) \(folder.shellQuoted) (or the folder in it that now holds \(image))"]
                let problem = id == "orbstack" && VMData.hasOrbStack(home: home) ? VMData.orbStackProblem(home: home) : nil
                return (problem.map { ["Warning: " + $0.detail] } ?? [])
                    + ["\(name) uses \(DiskUsage.text(bytes)) and moves its own data. After setup:"] + numbered(steps)
                    + ["  Quit \(name) each time before you unplug the SSD. One unplug while it runs can destroy this disk, so keep a backup on another disk."]
            }
    }

    /// Xcode is never moved by setup. These are the steps that also free the space.
    func xcodeAdvice(config: StorageConfig) -> [String] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: applications)) ?? []).sorted()
        let deadline = ContinuousClock.now + measuringTime
        return names.filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.flatMap { name -> [String] in
            let path = applications + "/" + name
            // A link has nothing to move, and Xcodes.app is another program.
            guard (try? StorageTransfer.info(path + "/Contents/Developer")).flatMap({ $0 }) != nil,
                  let node = (try? StorageTransfer.info(path)).flatMap({ $0 }), node.st_mode & S_IFMT == S_IFDIR else { return [] }
            let folder = (try? config.appsDirectory()) ?? config.xcodeRoot
            let tools = "/Library/Developer/CommandLineTools"
            let missing = FileManager.default.fileExists(atPath: tools + "/usr/bin/git") ? [] : ["xcode-select --install, and wait until it is done"]
            let bytes = DiskUsage.bytes(path, until: deadline)
            let size = ContinuousClock.now < deadline ? " uses \(DiskUsage.text(bytes))"
                : bytes >= 1_000_000_000 ? " uses more than \(DiskUsage.text(bytes))" : " is"
            return ["\(name)\(size) in \(applications). Setup does not move it. To move it after setup:"]
                + Self.numbered(missing + [
                    "sudo xcode-select --switch \(tools) (git and clang then work without the SSD)",
                    "macos-offload xcodes adopt \(path.shellQuoted) (copies and checks it, then asks before the old one goes to the Trash)",
                    "Open \(folder)/\(name), or in Terminal: macos-offload xcodes run \(name.shellQuoted) -- xcodebuild -version. "
                        + "Start the copy, build and run a simulator.",
                    "Empty the Trash only when that works. That frees the space."
                ])
        }
    }

    private static func numbered(_ steps: [String]) -> [String] { steps.enumerated().map { "  \($0 + 1). \($1)" } }

    // MARK: - questions

    private static let none: Set<String> = ["", "n", "no", "none"]

    /// Asks again when `read` returns nil. The third wrong answer stops setup.
    private func choose(_ question: String, _ read: ([String]) -> [String]?) throws -> [String] {
        for _ in 0..<3 {
            guard let answer = ask(question)?.trimmingCharacters(in: .whitespaces) else { return [] }
            if Self.none.contains(answer.lowercased()) { return [] }
            if let chosen = read(answer.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)) { return chosen }
        }
        throw Self.stopped
    }

    func chooseKept(_ ids: [String]) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        return try choose("Keep any of these on this Mac? Names with commas, or empty for none: ") { words in
            let wrong = words.filter { !ids.contains($0) }
            guard wrong.isEmpty else {
                say("Not in the list: \(wrong.joined(separator: ", ")). Names: \(ids.joined(separator: ", "))")
                return nil
            }
            return ids.filter(words.contains)
        }
    }

    func chooseOptional(_ extra: [Usage]) throws -> [String] {
        if extra.count == 1, let item = extra.first {
            let size = DiskUsage.text(item.bytes)
            let start = item.held ? "uses the files that are already there" : "starts empty there"
            let question = item.moves ? "Also move \(item.title) (\(size))?"
                : "Also use the SSD for the \(item.title)? It \(start). You can then delete the old \(size)."
            return yes(question, otherwise: false) ? [item.id] : []
        }
        guard !extra.isEmpty else { return [] }
        return try choose("Which of the optional ones go to the SSD? Numbers, all, or empty for none: ") { words in
            if words.map({ $0.lowercased() }) == ["all"] { return extra.map(\.id) }
            let chosen = words.map { word -> String? in
                if let number = Int(word), extra.indices.contains(number - 1) { return extra[number - 1].id }
                return extra.first { $0.id == word }?.id
            }
            guard chosen.allSatisfy({ $0 != nil }) else {
                say("Use the numbers 1 to \(extra.count), for example: 1,2")
                return nil
            }
            return extra.map(\.id).filter { chosen.contains($0) }
        }
    }

    /// Names that cannot be meant, before anything is shown.
    private func check(_ options: Options, installed: [String], links: [Component]) throws {
        let named = options.add ?? []
        let known = Components.optionalForSetup + Components.all.filter { $0.tier == .standard }.map(\.id)
        let unknown = named.filter { !(known + installed).contains($0) }
        guard unknown.isEmpty else {
            throw CommandError("--add accepts \(known.filter { !installed.contains($0) }.joined(separator: ", ")). For \(unknown.joined(separator: ", ")) use mounts install --profile yolo --only", exitCode: 64)
        }
        let strange = options.except.filter { Components.component($0) == nil }
        guard strange.isEmpty else {
            throw CommandError("unknown component: \(strange.joined(separator: ", ")). For the names run macos-offload components", exitCode: 64)
        }
        guard Set(named).isDisjoint(with: options.except) else { throw CommandError("--add and --except name the same component", exitCode: 64) }
        let onDisk = options.except.filter(installed.contains)
        guard onDisk.isEmpty else {
            throw CommandError("\(onDisk.joined(separator: ", ")) is already on the SSD. To move it back: macos-offload mounts restore --only \(onDisk.joined(separator: ","))", exitCode: 64)
        }
        if let link = links.first(where: { named.contains($0.id) }) {
            throw CommandError("\(link.title): the folder is your own link. Replace it with an ordinary folder first, or leave out \(link.id)", exitCode: 78)
        }
    }

    // MARK: - run

    public func run(config: StorageConfig, options: Options) throws {
        var actions = self.actions ?? MountActions(runner: runner)
        if let reporter { actions.onStep = { reporter.step($0) } }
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
        let first = installed.isEmpty
        let standard = Components.all.filter { $0.tier == .standard }.map(\.id)
        let named = options.add ?? []
        let links = Self.ownLinks((standard + Components.optionalForSetup).filter { !installed.contains($0) }, config: config)
        try check(options, installed: installed, links: links)
        // What the user keeps on this Mac stays there until it is named.
        let pinned = (saved?.pinned ?? []).filter { !named.contains($0) }
        let current = actions.effectiveConfig(config)
        func isOpen(_ id: String) -> Bool { !options.except.contains(id) && !pinned.contains(id) && !links.contains { $0.id == id } }
        func offered(_ id: String) -> Bool { isOpen(id) && actions.leftOut(id, current, saved) == nil }
        var base = first ? standard.filter(offered) : installed
        var missing = first ? [] : standard.filter { !installed.contains($0) && offered($0) }
        var extra = Self.usage(Components.optionalForSetup.filter { !installed.contains($0) && offered($0) }, config: config).filter { $0.bytes >= 50_000_000 }
        for index in extra.indices { extra[index].held = actions.filesOnSSD(extra[index].id, current, saved) != nil }

        say("SSD: \(root) (\(DiskUsage.text((try? SpaceReserve.volumeFreeBytes(at: root)) ?? 0)) free)")
        if let shimWarning { say(shimWarning) }
        say(first ? "These folders move to the SSD:" : "Already set up. Folders on this Mac that belong on the SSD:")
        Self.usage(base, config: config).forEach { say(Self.row("\($0.title) (\($0.id))", $0.bytes)) }
        let caches = OldCaches(config: config, actions: actions)
        let old = caches.find(base)
        let stores = Components.all.filter { base.contains($0.id) && $0.mounts(config: config).isEmpty }
        if first, !stores.isEmpty {
            say("The downloads and caches of these go to the SSD too. The size is what is in the old cache on this Mac:")
            for store in stores {
                let bytes = old.filter { $0.id == store.id }.reduce(Int64(0)) { $0 + $1.bytes }
                let title = "\(store.title) (\(store.id))"
                say(bytes == 0 ? "  " + title : Self.row(title, bytes))
            }
        }
        if !old.isEmpty {
            say("New downloads and caches go to the SSD. These old ones can be deleted:")
            old.forEach { say(Self.row($0.path.replacingOccurrences(of: config.home, with: "~"), $0.bytes) + $0.note) }
        }
        caches.kept(base + named).forEach(say)
        let coming = (first ? base : missing) + named.filter { !installed.contains($0) }
        if let notice = Components.copiesNotice(coming, home: config.home) { say(notice) }
        if !missing.isEmpty {
            say("Not on the SSD yet: \(missing.joined(separator: ", "))")
            Self.usage(missing, config: config).filter { $0.bytes > 0 }.forEach { say(Self.row($0.title, $0.bytes)) }
        }
        actions.pinnedNotes(pinned, config: config, saved: saved, adding: named).forEach(say)
        links.forEach { say("\($0.title): your own link, left as it is") }
        for id in standard where !installed.contains(id) && isOpen(id) {
            guard case .unusable(let why) = actions.leftOut(id, current, saved), let component = Components.component(id) else { continue }
            say("\(component.title): \(why), so it is left as it is")
        }
        if !extra.isEmpty {
            say("Optional. These tools stop working while the SSD is unplugged:")
            for (index, item) in extra.enumerated() {
                let start = item.held ? ", uses the files that are already on the SSD" : ", starts empty on the SSD"
                let title = "\(item.title) (\(item.id))" + (item.moves ? "" : start)
                say(Self.row(extra.count == 1 ? title : "\(index + 1). \(title)", item.bytes))
            }
        }
        XcodeLocations.places(base + missing, config: config, runner: runner).forEach(say)
        SimulatorRuntimeSpace.read(runner, folders: runtimeFolders)?.lines.forEach(say)
        let products = Self.productAdvice(home: config.home, root: root, installed: installed)
        if let problem = VMData.orbStackProblem(home: config.home, ids: installed, root: root), !products.contains("Warning: " + problem.detail) {
            say("Warning: " + problem.detail)
        }
        products.forEach(say)
        xcodeAdvice(config: config.replacingRoot(root)).forEach(say)

        var added = named
        var kept = options.except
        if interactive, kept.isEmpty, first || options.add == nil {
            kept = try chooseKept((first ? base : missing).filter { !named.contains($0) })
            base.removeAll { first && kept.contains($0) }
            missing.removeAll(where: kept.contains)
        }
        if options.add == nil, interactive {
            if !missing.isEmpty, yes("Add everything that is not on the SSD yet?", otherwise: true) { added = missing }
            added += try chooseOptional(extra)
        } else if options.add == nil, !(missing + extra.map(\.id)).isEmpty {
            say("To add them: macos-offload setup --add \((missing + extra.map(\.id)).joined(separator: ","))")
        }
        added.removeAll(where: installed.contains)
        added.removeAll(where: base.contains)
        guard !(base + added).isEmpty else { throw CommandError("Nothing is left to move to the SSD. Nothing was changed.", exitCode: 64) }
        let moving = Self.usage(base + added, config: config).filter(\.moves)
        let notice = Components.lossNotice(first ? base + added : added + moving.filter { $0.bytes > 0 }.map(\.id))
        let deletable = caches.find(base + added)
        caches.keepAdvice(deletable) { actions.canImport($0, current, saved) }.forEach(say)
        let size = OldCaches.total(deletable)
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
        if moving.contains(where: \.severalNames) { say(Components.severalNamesNotice) }
        notice.forEach(say)
        if interactive {
            say("Files are copied, checked and kept as a backup on the SSD. Quit Xcode, Simulator and running builds first.")
            guard yes("Start?", otherwise: true) else { throw Self.stopped }
        }

        if !options.dryRun {
            onStart?()
            let bytes = moving.reduce(0) { $0 + $1.bytes }
            if bytes >= 100_000_000 { say("Moving \(DiskUsage.text(bytes)). Every file is copied and compared, so this can take many minutes. Keep the SSD connected.") }
        }
        // Only a list can leave a link out, and only the yolo profile allows the optional ones.
        let whole = added.isEmpty && links.isEmpty
        let risky = (base + added).contains { Components.component($0)?.tier == .yolo }
        var request = whole && (first || kept.isEmpty) ? ComponentRequest(except: kept)
            : ComponentRequest(profile: risky ? .yolo : nil, only: base + added, except: kept)
        request.implied = base + missing
        let before = StorageSpace.macFree(home: config.home)
        defer { reporter?.finish() }
        let plan = try actions.install(config: config, toolPath: options.toolPath, scope: .user, load: options.load && !options.dryRun,
                                       dryRun: options.dryRun, components: request, localData: .migrate) {
            guard shims else { return [] }
            return try StorageActions(runner: runner).installShims(config: config, toolPath: options.toolPath, dryRun: options.dryRun)
        }
        reporter?.finish()
        ActionLogFormatter.messages(for: plan).forEach { say("==> " + $0) }
        if clean {
            if options.dryRun {
                try deletable.forEach { folder in
                    let reason = try caches.reasonToKeep(folder)
                    say("==> " + (reason.map { "Keep the \(folder.name): \($0)" } ?? "Delete the old " + folder.name))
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
        let moved = moving.reduce(Int64(0)) { $0 + $1.bytes }
        if let line = StorageSpace.change(before: before, after: StorageSpace.macFree(home: config.home), moved: moved) { say(line) }
        say("Ready. Open a new terminal. Before you unplug the SSD, run: macos-offload eject")
    }
}
