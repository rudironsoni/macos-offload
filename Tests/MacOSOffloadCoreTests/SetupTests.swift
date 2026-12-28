import Foundation
import Testing
@testable import MacOSOffloadCore

private func write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

private let megabyte = String(repeating: "x", count: 2_000_000)

private func diskInfo(_ changes: [String: Any] = [:]) throws -> Data {
    let info: [String: Any] = ["Internal": false, "FilesystemType": "apfs", "WritableVolume": true, "BusProtocol": "USB"]
    return try PropertyListSerialization.data(fromPropertyList: info.merging(changes) { $1 }, format: .xml, options: 0)
}

/// Real commands, except that no program of this Mac is seen.
struct QuietRunner: CommandRunning {
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        if executable == "/bin/ps" { return ProcessResult(exitCode: 0, stdout: "0 1 /sbin/launchd\n", stderr: "") }
        return try SystemCommandRunner().run(executable, arguments: arguments, environment: environment)
    }
}

// MARK: - the disk

@Test func setupOffersOnlyExternalWritableAPFSDisks() throws {
    #expect(Setup.disk("/Volumes/SSD", plist: try diskInfo())?.path == "/Volumes/SSD")
    for wrong: [String: Any] in [["Internal": true], ["FilesystemType": "exfat"], ["WritableVolume": false], ["BusProtocol": "Disk Image"]] {
        #expect(Setup.disk("/Volumes/SSD", plist: try diskInfo(wrong)) == nil, "\(wrong)")
    }
}

@Test func setupNeverPicksADiskWithoutAnAnswer() throws {
    let one = [Setup.Disk(path: "/Volumes/One", free: 5_000_000_000)]
    let two = one + [Setup.Disk(path: "/Volumes/Two", free: 6_000_000_000)]
    func setup(_ answer: String?) -> Setup { Setup(runner: EngineRunner(), ask: { _ in answer }, say: { _ in }) }

    #expect(try setup("").choose(from: one, interactive: true) == "/Volumes/One")
    #expect(try setup("2").choose(from: two, interactive: true) == "/Volumes/Two")
    for answer in ["n", nil] { #expect(throws: CommandError.self) { try setup(answer).choose(from: one, interactive: true) } }
    for answer in ["", "3", "0", "x", nil] { #expect(throws: CommandError.self) { try setup(answer).choose(from: two, interactive: true) } }
    let error = #expect(throws: CommandError.self) { try setup("y").choose(from: one, interactive: false) }
    #expect(error?.message.contains("--root") == true && error?.message.contains("/Volumes/One") == true)
    #expect(throws: CommandError.self) { try setup("y").choose(from: [], interactive: true) }
}

@Test func laterCommandsFindTheSavedDisk() throws {
    let world = try ComponentWorld()
    #expect(throws: CommandError.self) { try RootResolver.resolveRoot(explicitRoot: nil, home: world.config.home, environment: [:], runner: world.runner) }
    _ = try world.install(ComponentRequest(only: ["pip"]))
    #expect(try RootResolver.resolveRoot(explicitRoot: nil, home: world.config.home, environment: [:], runner: world.runner) == world.config.root)
    #expect(try RootResolver.resolveRoot(explicitRoot: "/Volumes/Other", home: world.config.home, environment: [:], runner: world.runner) == "/Volumes/Other")
}

@Test func doctorSaysInOneLineThatNothingIsSetUp() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let failed = Doctor(runner: EngineRunner()).run(config: config, requireShims: false, validateSimctl: false).checks.filter { $0.status == .fail }
    #expect(failed.map(\.label) == ["Not set up yet"])
    #expect(failed.first?.detail?.contains("macos-offload setup") == true)
}

// MARK: - Rust and JetBrains

@Test func rustAndJetBrainsAreNotMovedWhileTheyRun() throws {
    let home = "/Users/someone"
    for (id, path) in [("rustup", home + "/.rustup/toolchains/stable/bin/rustc"), ("rustup", home + "/.cargo/bin/cargo"),
                       ("jetbrains", "/Applications/PyCharm.app/Contents/MacOS/pycharm")] {
        let runner = EngineRunner { exe, _ in exe == "/bin/ps" ? ProcessResult(exitCode: 0, stdout: "\(getuid()) 42 \(path)\n", stderr: "") : nil }
        let error = #expect(throws: CommandError.self) { try EjectPreparation(runner: runner).requireIdleTools([id], home: home) }
        #expect(error?.message.contains(path) == true)
        try EjectPreparation(runner: runner).requireIdleTools(["devices"], home: home)
    }
}

// MARK: - old caches

@Test func oldCachesAreDeletedOnlyForToolsThatUseTheDisk() throws {
    let world = try ComponentWorld()
    let home = world.config.home
    let pip = home + "/Library/Caches/pip", go = home + "/go/pkg/mod", uv = home + "/.cache/uv"
    for path in [pip, go, uv] { try write(megabyte, to: path + "/file") }
    // Go makes its module folders read-only.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: go)
    try write("program", to: home + "/go/bin/tool")

    #expect(throws: CommandError.self) { try world.actions.cleanToolCaches(config: world.config, dryRun: false) }
    _ = try world.install(ComponentRequest(only: ["pip", "go"]))
    #expect(try world.actions.cleanToolCaches(config: world.config, dryRun: true).filter { $0.hasPrefix("Delete the old ") }.count == 2)
    #expect(FileManager.default.fileExists(atPath: pip) && FileManager.default.fileExists(atPath: go))

    // The storage of go is away, so its old files may be the only ones.
    let store = world.config.root + "/Tools/go.noindex"
    try FileManager.default.moveItem(atPath: store, toPath: store + "-away")
    _ = try world.actions.cleanToolCaches(config: world.config, dryRun: false)
    #expect(!FileManager.default.fileExists(atPath: pip))
    #expect(FileManager.default.fileExists(atPath: go))
    try FileManager.default.moveItem(atPath: store + "-away", toPath: store)

    _ = try world.actions.cleanToolCaches(config: world.config, dryRun: false)
    #expect(!FileManager.default.fileExists(atPath: go))
    #expect(FileManager.default.fileExists(atPath: uv + "/file"))
    #expect(FileManager.default.fileExists(atPath: home + "/go/bin/tool"))
    #expect(try world.actions.cleanToolCaches(config: world.config, dryRun: false) == ["No old caches to delete"])
}

@Test func oldCachesBehindALinkAreLeftAlone() throws {
    let world = try ComponentWorld()
    let elsewhere = try engineTemporaryDirectory()
    try write(megabyte, to: elsewhere + "/pip/file")
    try FileManager.default.createDirectory(atPath: world.config.home + "/Library", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: world.config.home + "/Library/Caches", withDestinationPath: elsewhere)
    _ = try world.install(ComponentRequest(only: ["pip"]))
    let caches = world.config.home + "/Library/Caches"
    #expect(try world.actions.cleanToolCaches(config: world.config, dryRun: false)
        == ["Keep the pip cache at \(caches)/pip: \(caches) is a link to \(elsewhere), so it is left as it is"])
    #expect(FileManager.default.fileExists(atPath: elsewhere + "/pip/file"))
}

// MARK: - the shell

@Test func theShellBlockIsAddedOnceAndRemovedExactly() throws {
    for before in ["", "export A=1\n", "export A=1", "# >>> other >>>\n\n"] {
        let config = StorageConfig(root: "/Volumes/SSD", home: try engineTemporaryDirectory())
        let file = config.home + "/.zshrc"
        if !before.isEmpty { try write(before, to: file) }
        let shell = ShellSettings(config: config)
        try shell.install("/old/macos-offload")
        try shell.install("/new path/macos-offload")
        let text = try String(contentsOfFile: file, encoding: .utf8)
        #expect(text.hasPrefix(before))
        #expect(text.components(separatedBy: "tools env").count == 2)
        #expect(text.contains("'/new path/macos-offload' tools env") && !text.contains("/old/"))
        #expect(shell.remove().count == 1)
        #expect(try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .newlines) == before.trimmingCharacters(in: .newlines))
        #expect(shell.remove().isEmpty)
    }
}

@Test func aLinkedOrBrokenShellFileIsNotEdited() throws {
    let config = StorageConfig(root: "/Volumes/SSD", home: try engineTemporaryDirectory())
    let file = config.home + "/.zshrc", target = config.home + "/dotfiles"
    try write("mine\n", to: target)
    try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: target)
    #expect(throws: CommandError.self) { try ShellSettings(config: config).install("/bin/macos-offload") }
    #expect(try String(contentsOfFile: target, encoding: .utf8) == "mine\n")
    #expect(ShellSettings(config: config).remove().isEmpty)

    try FileManager.default.removeItem(atPath: file)
    let broken = "# >>> macos-offload >>>\nexport MINE=1\n"
    try write(broken, to: file)
    #expect(throws: CommandError.self) { try ShellSettings(config: config).install("/bin/macos-offload") }
    #expect(ShellSettings(config: config).remove().first?.hasPrefix("Warning") == true)
    #expect(try String(contentsOfFile: file, encoding: .utf8) == broken)
}

// MARK: - the whole command

@Test func setupChangesNothingInADryRunOrAfterNo() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    try write(megabyte, to: config.home + "/Library/Caches/pip/file")
    try write("app", to: (config.home + "/Library/Developer/Xcode/DerivedData") + "/App/file")
    let before = try [config.root, config.home].map { try FileManager.default.subpathsOfDirectory(atPath: $0).sorted() }
    var options = Setup.Options(toolPath: "/tmp/macos-offload")
    let said = LockedBox([String]())
    var setup = Setup(runner: QuietRunner(), ask: { $0.hasPrefix("Start?") ? "n" : $0.hasPrefix("Keep any") ? "" : "y" }, say: { line in said.update { $0.append(line) } })
    setup.applications = try engineTemporaryDirectory()
    #expect(throws: CommandError.self) { try setup.run(config: config, options: options) }
    options.dryRun = true
    options.cleanCaches = true
    options.shell = true
    try setup.run(config: config, options: options)
    #expect(said.value.contains { $0.contains("Library/Caches/pip") && $0.contains("2 MB") })
    #expect(said.value.last?.contains("Nothing was changed") == true)
    #expect(try [config.root, config.home].map { try FileManager.default.subpathsOfDirectory(atPath: $0).sorted() } == before)
    options.add = ["orbstack"]
    #expect(throws: CommandError.self) { try setup.run(config: config, options: options) }
}

/// The real thing, with real disk images, in a temporary home. The agent is never loaded.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func setupMovesAndRestoresRealFolders() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: QuietRunner())
    let fm = FileManager.default
    let rust = config.home + "/.rustup/toolchains/stable/bin/rustc", editor = config.home + "/Library/Caches/JetBrains/PyCharm/index"
    let build = (config.home + "/Library/Developer/Xcode/DerivedData") + "/App/file", pip = config.home + "/Library/Caches/pip"
    for path in [rust, editor, build] { try write("keep " + path, to: path) }
    try fm.createSymbolicLink(atPath: config.home + "/.rustup/link", withDestinationPath: "toolchains/stable")
    try write(megabyte, to: pip + "/file")
    defer {
        for mount in ManagedMounts.catalogue(config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    var options = Setup.Options(toolPath: "/tmp/macos-offload")
    options.yes = true
    options.load = false
    options.add = ["rustup", "jetbrains"]
    options.cleanCaches = true
    options.shell = true
    let said = LockedBox([String]())
    var setup = Setup(runner: QuietRunner(), ask: { _ in Issue.record("asked a question"); return nil }, say: { line in said.update { $0.append(line) } })
    setup.applications = try engineTemporaryDirectory()
    setup.reporter = StepReporter { line in said.update { $0.append(line) } }
    try setup.run(config: config, options: options)
    let copy = try #require(said.value.firstIndex { $0.hasPrefix("Copy Rust toolchains to the SSD (") }, "\(said.value)")
    let done = try #require(said.value.firstIndex { $0.hasPrefix("==> ") })
    let free = try #require(said.value.firstIndex { $0.hasPrefix("This Mac now has ") })
    #expect(copy < done && done < free && said.value.last?.hasPrefix("Ready.") == true)

    for path in [rust, editor, build] { #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep " + path) }
    for id in ["rustup", "jetbrains", "derived-data"] {
        let mount = try #require(Components.mounts(ids: [id], config: config).first)
        #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    }
    #expect(!fm.fileExists(atPath: pip))
    #expect(try String(contentsOfFile: config.home + "/.zshrc", encoding: .utf8).contains("tools env"))

    // A second run asks for nothing new and keeps the optional ones.
    options.add = nil
    try setup.run(config: config, options: options)
    #expect(try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fm)?.components?.contains("rustup") == true)

    _ = try actions.restore(config: config, dryRun: false)
    for path in [rust, editor, build] {
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep " + path)
        #expect(try StorageTransfer.info(path)?.st_dev == StorageTransfer.info(config.home)?.st_dev)
    }
    #expect(try !String(contentsOfFile: config.home + "/.zshrc", encoding: .utf8).contains("macos-offload"))
}

// MARK: - a slow disk

/// Seen with a real simulator: a flush took more than a minute, and simctl refused to start.
@Test func aSlowFlushDoesNotHoldBackTheTools() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let attaches = world.runner.commands.filter { $0.contains("image attach") }.count
    let start = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    struct Slow: VolumeSyncing {
        let start: DispatchSemaphore, release: DispatchSemaphore
        func sync(mountPoint: String) throws { start.signal(); _ = release.wait(timeout: .now() + 20) }
    }
    let agent = MountAgent(actions: world.actions, flusher: MountFlusher(state: world.state, syncer: Slow(start: start, release: release)), flushInterval: 0.02)
    let context = MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(), flusher: MountFlusher())
    let timer = try #require(agent.startFlushTimer(config: world.config, effectiveRoot: EffectiveRootCache(), context: context))
    defer { timer.cancel(); for _ in 0..<50 { release.signal() } }
    #expect(start.wait(timeout: .now() + 5) == .success)

    let began = ContinuousClock.now
    try world.actions.reconcileInstalled(config: world.config)
    #expect(ContinuousClock.now - began < .seconds(5))
    #expect(world.runner.commands.filter { $0.contains("image attach") }.count == attaches)
    // Eject, repair and restore still wait for the flush.
    #expect(throws: CommandError.self) {
        try MountLifecycleFiles.withLock(config: world.config, fileManager: .default, timeoutSeconds: 0.1) {}
    }
}

/// The pause between flushes begins when one ends. Otherwise nothing else gets the lock.
@Test func flushesLeaveAPause() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    struct Slow: VolumeSyncing { func sync(mountPoint: String) throws { Thread.sleep(forTimeInterval: 0.4) } }
    let agent = MountAgent(actions: world.actions, flusher: MountFlusher(state: world.state, syncer: Slow()), flushInterval: 0.4)
    let context = MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(), flusher: MountFlusher())
    let timer = try #require(agent.startFlushTimer(config: world.config, effectiveRoot: EffectiveRootCache(), context: context))
    defer { timer.cancel() }
    Thread.sleep(forTimeInterval: 0.6)
    for _ in 0..<3 { try MountLifecycleFiles.withLock(config: world.config, fileManager: .default, timeoutSeconds: 3) {}; Thread.sleep(forTimeInterval: 0.5) }
}

/// A missing mount is still repaired before a tool starts.
@Test func aToolStillBringsBackAMissingMount() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    world.detachAll()
    try world.actions.reconcileInstalled(config: world.config)
    #expect(world.attached == ["archives"])
}

// MARK: - review of setup

@Test func setupFindsARenamedDisk() throws {
    let volume = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)/offload", home: try engineTemporaryDirectory())
    try FileManager.default.createDirectory(atPath: volume + "/offload/Tools/pip", withIntermediateDirectories: true)
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: "AAAA-1111", volumeRelativePath: "offload", components: ["pip"]),
                                  config: config, fileManager: .default)
    let runner = EngineRunner { executable, _ in
        executable == "/usr/sbin/diskutil" ? ProcessResult(exitCode: 0, stdout: "   Volume UUID:   AAAA-1111\n   Mount Point:   \(volume)\n   File System Personality:  APFS\n", stderr: "") : nil
    }
    var options = Setup.Options(toolPath: "/tmp/macos-offload")
    options.dryRun = true
    let said = LockedBox([String]())
    var setup = Setup(runner: runner, ask: { _ in nil }, say: { line in said.update { $0.append(line) } })
    setup.applications = try engineTemporaryDirectory()
    try setup.run(config: config, options: options)
    #expect(said.value.contains { $0.hasPrefix("SSD: \(volume)/offload") }, "\(said.value)")
}

/// The npm cache on the disk starts empty. Nothing is copied.
@Test func setupDoesNotPromiseToMoveTheNpmCache() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    try write(String(repeating: "x", count: 60_000_000), to: config.home + "/.npm/_cacache/file")
    let asked = LockedBox([String]())
    var setup = Setup(runner: QuietRunner(), ask: { question in asked.update { $0.append(question) }; return "n" }, say: { _ in })
    setup.applications = try engineTemporaryDirectory()
    #expect(throws: CommandError.self) { try setup.run(config: config, options: Setup.Options(toolPath: "/tmp/macos-offload")) }
    let npm = asked.value.first { $0.contains("npm") }
    #expect(npm?.contains("move") == false && npm?.contains("starts empty") == true, "\(asked.value)")

    // An earlier install left its cache on the disk.
    try write("x", to: config.root + "/Tools/npm/file")
    asked.update { $0 = [] }
    #expect(throws: CommandError.self) { try setup.run(config: config, options: Setup.Options(toolPath: "/tmp/macos-offload")) }
    let again = asked.value.first { $0.contains("npm") }
    #expect(again?.contains("already there") == true && again?.contains("starts empty") == false, "\(asked.value)")
}

// MARK: - a busy image

/// One refusal rolled back a whole restore, seen with the first text on GitHub and with the second on a Mac
/// with a high load. It was over a moment later. macOS has more texts, so the text must not matter.
@Test(arguments: [false, true], ["hdiutil: couldn't eject \"disk7\" - Resource busy", "Volume failed to eject", ""])
func aMomentarilyBusyImageDoesNotStopARemoval(alreadyUnmounted: Bool, message: String) throws {
    let tries = LockedBox(0)
    let state = LockedBox<LiveState?>(nil)
    let archives = LockedBox<ManagedMount?>(nil)
    let world = try ComponentWorld { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "eject", let mount = archives.value else { return nil }
        tries.update { $0 += 1 }
        if tries.value < 3 {
            // The volume can be gone already while the image itself is still busy.
            if alreadyUnmounted { state.value?.keepOnlyTheImage(mount) }
            return ProcessResult(exitCode: 1, stdout: "", stderr: message)
        }
        state.value?.detach(mount)
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
    state.update { $0 = world.state }
    world.ejectPatience = MountActions().ejectPatience
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    archives.update { $0 = mount }
    _ = try world.actions.unmount(managedMount: mount, dryRun: false)
    #expect(try tries.value == 3 && world.state.attachments().isEmpty)
}

@Test func anImageThatStaysInUseIsReportedAsBusy() throws {
    let world = try ComponentWorld { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "eject" else { return nil }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "Volume failed to eject")
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    var actions = world.actions
    actions.ejectPatience = 0.6
    let error = #expect(throws: CommandError.self) { try actions.unmount(managedMount: mount, dryRun: false) }
    #expect(error?.exitCode == 75 && error?.message.contains("Volume failed to eject") == true)
    #expect(world.runner.commands.filter { $0.hasPrefix("/usr/sbin/diskutil eject") }.count >= 2)
    #expect(try world.state.mounts().entry(at: mount.mountPoint) != nil)
}
