import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private let bootstrapFails: EngineRunner.Handler = { executable, arguments in
    executable == "/bin/launchctl" && arguments.first == "bootstrap"
        ? ProcessResult(exitCode: 5, stdout: "", stderr: "Bootstrap failed: 5: Input/output error") : nil
}

private func put(_ text: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

// MARK: - a failed repair restores the agent it replaced

/// A repair with a new tool path and local data, whose launchctl bootstrap fails.
private func failedRepair(_ world: ComponentWorld, busy: Bool = false) throws -> (agent: String, marker: String) {
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = try #require(text(world.config.mountUserLaunchAgentPath))
    ManagedMounts.catalogue(config: world.config).forEach(world.state.close)
    let path = world.config.mountArchivesMount
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    try put("original", at: path + "/marker")
    if busy { world.failEject = ["archives"] }
    let error = #expect(throws: CommandError.self) {
        try world.actions.install(config: world.config, toolPath: "/tmp/new-macos-offload", scope: .user, load: true,
                                  dryRun: false, localData: .backupOnly)
    }
    #expect(error?.message.contains("Bootstrap failed") == true)
    return (agent, path + "/marker")
}

@Test func failedRepairRestoresThePreviousAgentAndClearsTheJournal() throws {
    let world = try ComponentWorld(extra: bootstrapFails)
    let (agent, marker) = try failedRepair(world)
    #expect(text(world.config.mountUserLaunchAgentPath) == agent)
    #expect(try enginePermissions(world.config.mountUserLaunchAgentPath) == 0o644)
    #expect(text(marker) == "original")
    try MountOperation.requireClear(world.config)
}

/// Without local data there is no journal. The agent file still has to come back.
@Test func failedRepairWithoutLocalDataRestoresThePreviousAgent() throws {
    let world = try ComponentWorld { executable, arguments in
        if executable == "/bin/launchctl", arguments.first == "print" {
            return ProcessResult(exitCode: 113, stdout: "", stderr: "Could not find service")
        }
        return bootstrapFails(executable, arguments)
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = try #require(text(world.config.mountUserLaunchAgentPath))
    #expect(throws: CommandError.self) {
        try world.actions.repair(config: world.config, toolPath: "/tmp/new-macos-offload", scope: .user, load: true, dryRun: false)
    }
    #expect(text(world.config.mountUserLaunchAgentPath) == agent)
    #expect(try enginePermissions(world.config.mountUserLaunchAgentPath) == 0o644)
    #expect(world.saved()?.components == ["archives"])
}

@Test func recoverRestoresTheAgentThatAnInterruptedRepairReplaced() throws {
    let world = try ComponentWorld(extra: bootstrapFails)
    let (agent, marker) = try failedRepair(world, busy: true)
    #expect(throws: CommandError.self) { try MountOperation.requireClear(world.config) }
    #expect(text(world.config.mountUserLaunchAgentPath) != agent)
    world.failEject = []
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(text(world.config.mountUserLaunchAgentPath) == agent)
    #expect(text(marker) == "original")
    try MountOperation.requireClear(world.config)
}

@Test func recoverStillRefusesAnAgentSomebodyElseChanged() throws {
    let world = try ComponentWorld(extra: bootstrapFails)
    _ = try failedRepair(world, busy: true)
    world.failEject = []
    try put("edited by the user", at: world.config.mountUserLaunchAgentPath)
    #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
    #expect(text(world.config.mountUserLaunchAgentPath) == "edited by the user")
    #expect(throws: CommandError.self) { try MountOperation.requireClear(world.config) }
}

/// A first install has no saved configuration. Its journal has to find the volume by UUID too.
@Test func recoverFindsTheDiskOfAnInterruptedFirstInstallAtANewMountPoint() throws {
    let home = try engineTemporaryDirectory()
    let current = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-\(UUID().uuidString)", home: home)
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/sbin/diskutil" && arguments.first == "info"
            ? diskInfo(["VolumeUUID": "SSD", "MountPoint": current]) : nil
    }
    try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
    let mounts = Components.mounts(ids: ["archives"], config: config)
    var journal = try MountOperation(kind: .install, config: config, uuid: "SSD", previous: nil, mounts: mounts, table: [])
    let stage = journal.stage(mounts[0])
    try put("original", at: stage + "/marker")
    journal.staged["archives"] = try StorageTransfer.info(stage)?.st_ino
    try journal.save(config)

    _ = try MountActions(runner: runner, state: FakeMountState()).recover(config: config, dryRun: false)
    #expect(text(config.mountArchivesMount + "/marker") == "original")
    try MountOperation.requireClear(config)
}

// MARK: - a missing tool folder does not keep the images away

@Test func missingToolAndInstallerFoldersDoNotStopTheImagesFromMounting() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "runtime-installers", "uv"]))
    world.detachAll()
    let cache = world.config.root + "/Tools/uv.noindex"
    try FileManager.default.removeItem(atPath: cache)
    try FileManager.default.removeItem(atPath: world.config.runtimeInstallers)

    try world.actions.reconcileInstalled(config: world.config)

    #expect(world.attached == ["archives"])
    #expect(world.snapshot()?.state == .ready)
    #expect(world.snapshot()?.lastError?.contains("uv") == true)
    // The images are usable, and status still names what is missing.
    let report = world.status()
    #expect(!report.passed)
    #expect(report.checks.contains { $0.label == "uv storage" && $0.status == .fail })
    #expect(report.checks.contains { $0.label == "Runtime installer directory exists" && $0.status == .fail })
    #expect(!FileManager.default.fileExists(atPath: cache))
    let plan = WrapperRunner(runner: world.runner).plan(.xcodebuild, arguments: ["archive"], config: world.config, dryRun: true)
    guard case .exec = plan else { Issue.record("refused: \(plan)"); return }

    // The command and the agent mount the images first, then report the folder.
    world.detachAll()
    let error = #expect(throws: CommandError.self) { try world.actions.reconcile(config: world.config, dryRun: false) }
    #expect(error?.message.contains("uv") == true)
    #expect(world.attached == ["archives"])
    world.detachAll()
    #expect(throws: CommandError.self) { try AgentLifecycle(config: world.config, actions: world.actions, flusher: MountFlusher(state: world.state)).reconcile() }
    #expect(world.attached == ["archives"])
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["uv"]), config: world.config, dryRun: false)
    #expect(world.snapshot()?.lastError == nil)

    _ = try world.install(ComponentRequest(only: ["uv"]))
    #expect(world.snapshot()?.lastError == nil)
    #expect(world.status().checks.contains { $0.label == "uv storage" && $0.status == .pass })
}

// MARK: - the agent of another home

@Test(arguments: ["other-home", "this-home", "submitted"])
func uninstallOnlyMindsTheAgentOfItsOwnHome(_ owner: String) throws {
    let paths = LockedBox("")
    let world = try ComponentWorld { executable, arguments in
        guard executable == "/bin/launchctl", arguments.first == "print" else { return nil }
        return ProcessResult(exitCode: 0, stdout: """
        \(arguments.last ?? "") = {
        \tactive count = 1
        \tpath = \(paths.value)
        \ttype = LaunchAgent
        \tstate = running
        \tstdout path = /tmp/ignored
        }
        """, stderr: "")
    }
    let own = world.config.mountUserLaunchAgentPath
    paths.update { $0 = owner == "this-home" ? own : owner == "submitted" ? "(submitted by launchctl[1])"
        : "/Users/somebody/Library/LaunchAgents/" + (own as NSString).lastPathComponent }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    if owner == "other-home" {
        _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
        #expect(world.attached.isEmpty)
        #expect(world.saved() == nil)
    } else {
        #expect(throws: CommandError.self) {
            try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
        }
        #expect(world.attached == ["archives"])
    }
    #expect(!world.runner.commands.contains { $0.contains("bootout") })
}

@Test func unloadNeverStopsTheAgentOfAnotherHome() throws {
    let world = try ComponentWorld { executable, arguments in
        executable == "/bin/launchctl" && arguments.first == "print"
            ? ProcessResult(exitCode: 0, stdout: "x = {\n\tpath = /Users/somebody/Library/LaunchAgents/a.plist\n}\n", stderr: "") : nil
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: false)
    #expect(!world.runner.commands.contains { $0.contains("bootout") })
}

// MARK: - compaction has no time limit

private final class TimeoutRunner: CommandRunning, @unchecked Sendable {
    let compactLimits = LockedBox<[TimeInterval]>([])
    private let base = EngineRunner()
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        try run(executable, arguments: arguments, environment: environment, timeoutSeconds: 300)
    }
    func run(_ executable: String, arguments: [String], environment: [String: String], timeoutSeconds: TimeInterval) throws -> ProcessResult {
        if arguments.first == "compact" { compactLimits.update { $0.append(timeoutSeconds) } }
        return try base.run(executable, arguments: arguments, environment: environment)
    }
}

@Test func compactionIsNeverCutOff() throws {
    let (config, _) = try engineFixture()
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: config.root, volumeUUID: "local:" + config.root, components: ["previews"]),
        config: config, fileManager: .default)
    for mount in Components.mounts(ids: ["previews"], config: config) { try writeCapacity(ComponentWorld.capacity, of: mount.imagePath) }
    let runner = TimeoutRunner()
    var actions = MountActions(runner: runner, state: FakeMountState())
    actions.isStopped = { false }
    _ = try actions.compact(config: config, only: nil, dryRun: false)
    #expect(runner.compactLimits.value == [.infinity])
    // The real runner accepts it.
    #expect(try SystemCommandRunner().run("/usr/bin/true", arguments: [], environment: [:], timeoutSeconds: .infinity).succeeded)
}

// MARK: - a failed first install is forgotten

@Test func failedFirstInstallLeavesNoSelectionBehind() throws {
    let world = try ComponentWorld()
    world.failAttach = ["previews"]
    let error = #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives", "previews"])) }
    #expect(error?.message.contains("attach failed for previews") == true)
    #expect(world.attached.isEmpty)
    #expect(world.saved() == nil)
    #expect(world.snapshot() == nil)
    #expect(!FileManager.default.fileExists(atPath: world.config.mountArchivesMount), "it did not exist before")
    #expect(FileManager.default.fileExists(atPath: world.config.mountArchivesImage))

    _ = try world.install(ComponentRequest(only: ["archives"]))
    #expect(world.attached == ["archives"])
    #expect(world.saved()?.components == ["archives"])
}

@Test func failedFirstInstallKeepsTrackOfABusyImage() throws {
    let world = try ComponentWorld()
    world.failAttach = ["previews"]
    world.failEject = ["archives"]
    let error = #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives", "previews"])) }
    #expect(error?.message.contains("archives needs recovery") == true)
    #expect(world.attached == ["archives"])
    // The whole selection stays, so that a plain retry finishes it.
    #expect(world.saved()?.components == ["archives", "previews"])
    #expect(world.snapshot()?.state == .failed)

    world.failAttach = []
    world.failEject = []
    _ = try world.install()
    #expect(world.attached == ["archives", "previews"])
    #expect(world.snapshot()?.state == .ready)
}

/// With local data the journal is what finishes the job, so the advice must not name repair.
@Test func failedFirstInstallWithAJournalOnlyAdvisesRecovery() throws {
    let world = try ComponentWorld()
    try put("original", at: world.config.mountArchivesMount + "/marker")
    world.failAttach = ["previews"]
    world.failEject = ["archives"]
    let error = #expect(throws: CommandError.self) {
        try world.install(ComponentRequest(only: ["archives", "previews"]), localData: .backupOnly)
    }
    #expect(error?.message.contains("Run mounts recover") == true)
    #expect(error?.message.contains("run mounts repair") == false)
    world.failEject = []
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(text(world.config.mountArchivesMount + "/marker") == "original")
    #expect(world.saved() == nil)
}

@Test func failedFirstMigrationSaysHowToRetry() throws {
    let world = try ComponentWorld()
    world.failAttach = ["archives"]
    try put("original", at: world.config.mountArchivesMount + "/marker")
    let error = #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives"]), localData: .migrate) }
    #expect(error?.message.contains("run the same command again") == true)
    #expect(text(world.config.mountArchivesMount + "/marker") == "original")
    #expect(world.saved() == nil)
    world.failAttach = []
    _ = try world.install(ComponentRequest(only: ["archives"]), localData: .migrate)
    #expect(text(world.config.mountArchivesMount + "/marker") == "original")
}

@Test func failedFirstInstallRemovesTheAgentItWrote() throws {
    let world = try ComponentWorld(extra: bootstrapFails)
    #expect(throws: CommandError.self) {
        try world.actions.install(config: world.config, toolPath: "/tmp/macos-offload", scope: .user, load: true,
                                  dryRun: false, components: ComponentRequest(only: ["archives"]))
    }
    #expect(world.attached.isEmpty)
    #expect(world.saved() == nil)
    #expect(!FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
}

// MARK: - our own shims can be updated for a new root

@Test func shimsWithAnotherRootAreUpdatedAndForeignOnesAreKept() throws {
    let home = try engineTemporaryDirectory()
    let old = StorageConfig(root: "/tmp/It's an old disk", home: home)
    let new = StorageConfig(root: "/tmp/new", home: home)
    let shims = StorageActions(runner: EngineRunner())
    _ = try shims.installShims(config: old, toolPath: "/tmp/old-tool", dryRun: false)
    _ = try shims.installShims(config: new, toolPath: "/tmp/macos-offload", dryRun: false)
    let written = ShimTemplates.renderAll(config: new, toolPath: "/tmp/macos-offload")
    for shim in written {
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: new.shimDirectory + "/" + shim.name) == "/tmp/macos-offload")
    }
    // 0.3.3 wrote no marker line.
    let legacy = "#!/bin/zsh\nset -euo pipefail\n\nexec /tmp/tool wrap-simctl --root \(old.root.shellQuoted) --home \(home.shellQuoted) \"$@\""
    #expect(ShimTemplates.matchesInstalled(legacy, name: "simctl", config: new))

    let path = new.shimDirectory + "/simctl"
    let ours = try #require(written.first { $0.name == "simctl" }).body
    let injected = ours.replacingOccurrences(of: "--root /tmp/new", with: "--root /tmp/new; touch /tmp/x; true")
    let otherHome = ours.replacingOccurrences(of: "--home \(home)", with: "--home /Users/somebody")
    for changed in [ours + "\necho edited", injected, otherHome] {
        try FileManager.default.removeItem(atPath: path)
        try put(changed, at: path)
        #expect(throws: CommandError.self) { try shims.installShims(config: old, toolPath: "/tmp/macos-offload", dryRun: false) }
        #expect(text(path) == changed)
    }
}

@Test func launchersOfAMovedToolAreUpdatedAndRemoved() throws {
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/tmp/It's a disk", home: home)
    var launchers = ToolLaunchers(config: config, ids: ["homebrew", "npm"])
    for name in ["brew", "npm", "npx"] {
        try put("", at: home + "/bin/" + name)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/bin/" + name)
    }
    launchers.search = [home + "/bin"]
    let path = home + "/.local/bin/brew"
    func target() -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }
    var undo: [() throws -> Void] = []
    _ = try launchers.install("/old/macos-offload", dryRun: false, undo: &undo)
    undo = []
    _ = try launchers.install("/new/macos-offload", dryRun: false, undo: &undo)
    #expect(target() == "/new/macos-offload")
    for revert in undo.reversed() { try revert() }
    #expect(target() == "/old/macos-offload")
    #expect(launchers.remove() == ["brew", "npm", "npx"].map { "Remove the \($0) launcher" })
    #expect(target() == nil)
}

/// A disk that came back as "Name 1" is a temporary address. Scripts that name it would stop
/// working at the next reconnect.
@Test func scriptsKeepTheConfiguredRootWhileTheDiskIsMountedElsewhere() throws {
    let home = try engineTemporaryDirectory()
    let current = StorageConfig(root: try engineTemporaryDirectory(), home: home)
    let configured = StorageConfig(root: "/Volumes/macos-offload-test-\(UUID().uuidString)", home: home)
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: configured.root, volumeUUID: "SSD", volumeRelativePath: "", components: ["homebrew"]),
        config: configured, fileManager: .default)
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/sbin/diskutil" && arguments.first == "info"
            ? diskInfo(["VolumeUUID": "SSD", "MountPoint": current.root]) : nil
    }
    let shims = StorageActions(runner: runner)
    // Links carry no root. Only a script in another folder does.
    for root in [configured.root, current.root] {
        let place = StorageConfig(root: root, home: home, shimDirectory: home + "/other")
        _ = try shims.installShims(config: place, toolPath: "/tmp/macos-offload", dryRun: false)
    }
    #expect(text(home + "/other/simctl")?.contains(configured.root) == true)

    _ = try MountActions(runner: runner, state: FakeMountState(), reserve: SpaceReserve(freeBytes: { _ in 0 }))
        .install(config: current, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false)
    #expect(text(configured.mountUserLaunchAgentPath)?.contains("<string>\(configured.root)</string>") == true)
}

// MARK: - sockets and pipes hold no data

@Test func socketsAndPipesAreSkippedAndReported() throws {
    let world = try ComponentWorld()
    let folder = world.config.mountArchivesMount
    try put("keep", at: folder + "/data/file")
    try #require(mkfifo(folder + "/data/pipe", 0o600) == 0)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(descriptor) }
    // A socket path is limited to 104 bytes. Bind it with a relative name in a short folder.
    let short = "/tmp/mo-\(UUID().uuidString.prefix(8))"
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: short.utf8) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    try #require(bound == 0)
    try #require(rename(short, folder + "/data/socket") == 0)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder + "/data")

    let actions = try world.install(ComponentRequest(only: ["archives"]), localData: .backupOnly)

    #expect(actions.contains { $0.contains("Skip") && $0.contains("data/pipe") && $0.contains("data/socket") })
    let token = try #require(FileManager.default.contentsOfDirectory(atPath: world.config.mountUserBackupRoot).first)
    let backup = world.config.mountUserBackupRoot + "/\(token)/archives/data"
    #expect(try FileManager.default.contentsOfDirectory(atPath: backup) == ["file"])
    #expect(text(backup + "/file") == "keep")
    #expect(try enginePermissions(backup) == 0o555)
}

@Test func verificationStillNoticesAMissingFileNextToAPipe() throws {
    let source = try engineTemporaryDirectory()
    let destination = try engineTemporaryDirectory()
    try put("a", at: source + "/a")
    try #require(mkfifo(source + "/pipe", 0o600) == 0)
    try StorageTransfer.copy(source, to: destination)
    try StorageTransfer.verify(source, destination)
    try FileManager.default.removeItem(atPath: destination + "/a")
    #expect(throws: CommandError.self) { try StorageTransfer.verify(source, destination) }
}

// MARK: - shims after an uninstall

@Test(arguments: [WrapperKind.simctl, .xcodebuild, .xcrun])
func shimsWithoutAnInstallRunTheRealTool(_ kind: WrapperKind) throws {
    let config = StorageConfig(root: "/Volumes/macos-offload-test-\(UUID().uuidString)", home: try engineTemporaryDirectory())
    let arguments = kind == .simctl ? ["list"] : kind == .xcrun ? ["simctl", "list"] : ["archive"]
    let runner = WrapperRunner(runner: EngineRunner())
    let executable = kind == .xcodebuild ? "/usr/bin/xcodebuild" : "/usr/bin/xcrun"
    let expected = (kind == .simctl ? ["simctl"] : []) + arguments
    #expect(runner.plan(kind, arguments: arguments, config: config)
        == .exec(executable: executable, arguments: expected, environment: [:], warning: nil))

    // An interrupted first install has a journal and no configuration yet. The real tool
    // could fill a folder that recovery has to put back.
    try put("{}", at: MountOperation.path(config))
    guard case .refuse(_, 75) = runner.plan(kind, arguments: arguments, config: config) else {
        Issue.record("not refused during an unfinished operation")
        return
    }
    try FileManager.default.removeItem(atPath: MountOperation.path(config))

    // Installed, with the disk away: still refused.
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: config.root, volumeUUID: "local:x", components: ["devices", "derived-data", "archives"]),
        config: config, fileManager: .default)
    guard case .refuse(_, 69) = runner.plan(kind, arguments: arguments, config: config) else {
        Issue.record("not refused")
        return
    }
}
