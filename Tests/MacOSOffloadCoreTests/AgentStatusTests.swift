import Foundation
import Testing
@testable import MacOSOffloadCore

/// What launchctl answers about the agent of `ComponentWorld`.
struct FakeAgent: Sendable {
    var loaded = true
    var pid: Int? = 77
    var lastExit: String?
    var disabled = false

    func answer(_ executable: String, _ arguments: [String]) -> ProcessResult? {
        guard executable == "/bin/launchctl" else { return nil }
        switch arguments.first {
        case "print" where loaded:
            var lines = ["gui/501/label = {", "\tstate = \(pid == nil ? "not running" : "running")"]
            if let pid { lines.append("\tpid = \(pid)") }
            if let lastExit { lines.append("\tlast exit code = \(lastExit)") }
            return ProcessResult(exitCode: 0, stdout: lines.joined(separator: "\n"), stderr: "")
        case "print-disabled":
            let label = "io.github.rudironsoni.macos-offload.mounts-user"
            return ProcessResult(exitCode: 0, stdout: "\tdisabled services = {\n\t\t\"\(label)\" => \(disabled ? "disabled" : "enabled")\n\t}\n", stderr: "")
        case "bootstrap" where disabled:
            return ProcessResult(exitCode: 5, stdout: "", stderr: "Bootstrap failed: 5: Input/output error")
        default: return nil
        }
    }
}

func installedWorld(_ agent: LockedBox<FakeAgent> = LockedBox(FakeAgent()),
                    extra: @escaping EngineRunner.Handler = { _, _ in nil }) throws -> ComponentWorld {
    let world = try ComponentWorld { extra($0, $1) ?? agent.value.answer($0, $1) }
    agent.update { $0.loaded = false }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    agent.update { $0.loaded = true }
    try AgentRecord.write(world.config)
    return world
}

extension ComponentWorld {
    func unplug() throws {
        detachAll()
        try FileManager.default.moveItem(atPath: config.root, toPath: config.root + ".away")
    }

    func plugIn() throws {
        try FileManager.default.moveItem(atPath: config.root + ".away", toPath: config.root)
    }

    /// `actions` with room on the disk, so that a healthy install passes.
    var roomy: MountActions {
        MountActions(runner: runner, state: state, reserve: SpaceReserve(freeBytes: { _ in 1 << 40 }), probe: StaticMountProbe(dead: []))
    }

    func check() -> MountStatusReport { roomy.status(config: config, scope: .user) }

    func doctor() -> DoctorReport {
        Doctor(runner: runner, actions: roomy).run(config: config, requireShims: false, validateSimctl: false)
    }

    func addLocalFile(_ path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        try "local".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    }

    /// What `mounts status` prints.
    var printed: [String] { MountStatusFormatter.messages(for: check()) }
}

// MARK: - the SSD is unplugged

@Test func anUnpluggedDiskIsOneOfflineLineAndNotAFault() throws {
    let world = try installedWorld()
    #expect(world.check().exitCode == 0)
    #expect(world.doctor().exitCode == 0, "\(world.doctor().checks.filter { $0.status == .fail })")
    try world.unplug()

    let report = world.check()
    #expect(world.printed == ["OFFLINE The SSD is not connected. Connect it to continue."])
    #expect(report.exitCode == 69 && !report.passed && report.failureCount == 0)

    let doctor = world.doctor()
    #expect(doctor.checks.filter { $0.status != .pass }.map(\.humanLine) == ["OFFLINE The SSD is not connected. Connect it to continue."])
    #expect(doctor.exitCode == 69 && !doctor.passed && doctor.failureCount == 0)
}

@Test func offlineStatusStillShowsTheAgentAndLocalFilesWithTheTextOfTheNotification() throws {
    let agent = LockedBox(FakeAgent())
    let world = try installedWorld(agent)
    try world.unplug()
    try world.addLocalFile(world.config.mountArchivesMount)
    agent.update { $0.pid = nil; $0.lastExit = "78: EX_CONFIG" }

    let command = AgentLifecycle.repairCommand(world.config)
    for lines in [world.printed, world.doctor().checks.map(\.humanLine)] {
        #expect(lines.contains { $0.hasPrefix("OFFLINE ") })
        #expect(lines.contains { $0.contains("Local files in archives") && $0.contains("separate backup") && $0.contains(command) })
        #expect(lines.contains { $0.hasPrefix("FAIL Mount agent is not running") && $0.contains("78") })
    }
    #expect(world.check().exitCode == 69)
}

@Test func aDeletedFolderOnAConnectedDiskIsNotCalledOffline() throws {
    let world = try installedWorld { _, args in
        args == ["info", "DISK-ID"]
            ? ProcessResult(exitCode: 0, stdout: "Volume UUID: DISK-ID\nMounted: Yes\nMount Point: /private/tmp\n", stderr: "") : nil
    }
    let gone = "mo-no-such-folder-\(UUID().uuidString)"
    let config = StorageConfig(root: "/private/tmp/" + gone, home: world.config.home)
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: "DISK-ID",
        volumeRelativePath: gone, components: ["archives"]), config: config, fileManager: .default)
    let report = world.actions.status(config: config, scope: .user)
    #expect(report.exitCode == 1)
    #expect(report.checks.contains { $0.status == .fail && $0.label == "External SSD identity" })
}

// MARK: - the agent

@Test func anAgentWithoutAProcessIsNotRunning() throws {
    let agent = LockedBox(FakeAgent())
    let world = try installedWorld(agent)
    #expect(world.check().checks.contains { $0.status == .pass && $0.label == "Mount agent is running" })

    agent.update { $0.pid = nil; $0.lastExit = "78: EX_CONFIG" }
    let failed = try #require(world.check().checks.first { $0.label == "Mount agent is not running" })
    #expect(failed.status == .fail)
    #expect(failed.detail?.contains("exit status 78") == true)
    #expect(failed.detail?.contains("macos-offload mounts repair --load") == true)
    #expect(world.doctor().checks.contains(failed))

    // launchd starts it in a moment. That is no reason to fail a setup that just ended.
    agent.update { $0.lastExit = "(never exited)" }
    #expect(world.check().checks.first { $0.label == "Mount agent is not running" }?.status == .warn)
}

@Test func aLoginItemThatIsTurnedOffIsNamedWithTheSteps() throws {
    let agent = LockedBox(FakeAgent())
    let world = try installedWorld(agent)
    agent.update { $0.loaded = false; $0.disabled = true }
    for report in [world.check().checks, world.doctor().checks] {
        let check = try #require(report.first { $0.label == "Mount agent is turned off" })
        #expect(check.status == .fail)
        #expect(check.detail?.contains("System Settings > General > Login Items") == true)
        #expect(check.detail?.contains("macos-offload mounts repair --load") == true)
    }
    #expect(world.printed.contains { $0.contains("Mount agent is turned off") })
    let error = #expect(throws: CommandError.self) {
        try world.actions.repair(config: world.config, toolPath: "/tmp/macos-offload", scope: .user, load: true, dryRun: false)
    }
    #expect(error?.message.contains("System Settings > General > Login Items") == true)
}

@Test func anAgentOfAnotherVersionIsReported() throws {
    let world = try installedWorld()
    #expect(!world.check().checks.contains { $0.label.contains("another version") })
    try #"{"version":"0.0.1"}"#.write(toFile: AgentRecord.path(world.config), atomically: true, encoding: .utf8)
    let check = try #require(world.check().checks.first { $0.label == "Mount agent is another version" })
    #expect(check.status == .warn)
    #expect(check.detail?.contains("0.0.1") == true && check.detail?.contains("macos-offload mounts repair --load") == true)
    // An agent from before the record existed.
    try FileManager.default.removeItem(atPath: AgentRecord.path(world.config))
    #expect(world.check().checks.contains { $0.label == "Mount agent is another version" })
}

// MARK: - macOS updates

@Test func aMacOSUpdateAsksForDoctorUntilItPasses() throws {
    let world = try installedWorld()
    #expect(world.doctor().passed)
    #expect(DoctorRecord.build(world.config) == DoctorRecord.currentBuild)
    try DoctorRecord.write(world.config, build: "00A000")
    let line = "WARN macOS was updated since the last check: run macos-offload doctor"
    #expect(world.printed.contains(line))

    // A doctor run that fails, or runs without the disk, proves nothing.
    try world.unplug()
    _ = world.doctor()
    #expect(world.printed.contains(line))
    try world.plugIn()
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    #expect(world.doctor().passed)
    #expect(!world.printed.contains(line))
}

@Test func uninstallRemovesTheRecords() throws {
    let world = try installedWorld()
    _ = world.doctor()
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: true)
    #expect(FileManager.default.fileExists(atPath: AgentRecord.path(world.config)))
    let quiet = MountActions(runner: EngineRunner(), state: world.state, probe: StaticMountProbe(dead: []))
    world.detachAll()
    _ = try quiet.uninstall(config: world.config, scope: .user, unload: true, dryRun: false)
    #expect(!FileManager.default.fileExists(atPath: AgentRecord.path(world.config)))
    #expect(!FileManager.default.fileExists(atPath: DoctorRecord.path(world.config)))
}

@Test func theWriteProbeNeverTouchesAFolderThatIsNotTheMount() throws {
    let world = try installedWorld()
    let path = world.config.mountArchivesMount
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    let entry = try #require(world.state.mounts().entry(at: path))
    let before = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    #expect(throws: CommandError.self) { try WriteProbe.run(entry) }
    #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == before)
}

@Test func aFullDiskIsNotSentToRepair() throws {
    let world = try installedWorld()
    func line(_ code: Int32, free: Int64) throws -> String {
        var actions = MountActions(runner: world.runner, state: world.state, reserve: SpaceReserve(freeBytes: { _ in free }),
                                   probe: StaticMountProbe(dead: []))
        actions.writeProbe = { throw WriteProbe.failure("write", $0.mountPoint, code) }
        let check = try #require(actions.writeChecks(config: world.config).first)
        #expect(check.status == .fail)
        return check.humanLine
    }
    for code in [ENOSPC, EDQUOT] {
        let ssd = try line(code, free: 1_000_000)
        #expect(ssd.contains("The SSD is full") && !ssd.contains("repair") && !ssd.contains("reserve --release"), "\(ssd)")
        let image = try line(code, free: 1 << 40)
        #expect(image.contains("The archives image is full") && image.contains(world.config.mountArchivesMount) && !image.contains("repair"), "\(image)")
    }
    // The reserve is only offered when it is there.
    try FileManager.default.createDirectory(atPath: world.config.xcodeRoot, withIntermediateDirectories: true)
    try "x".write(toFile: world.config.spaceReservePath, atomically: true, encoding: .utf8)
    #expect(try line(ENOSPC, free: 1_000_000).contains("macos-offload mounts reserve --release"))
    for code in [EROFS, EIO] {
        let other = try line(code, free: 1 << 40)
        #expect(other.contains(String(cString: strerror(code))) && other.hasSuffix("Run macos-offload mounts repair"), "\(other)")
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func theWriteProbeWorksOnARealImageAndLeavesNothing() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: c).first)
    defer { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: [mount.id]))
    let entry = try #require(actions.state.mounts().entry(at: mount.mountPoint))
    let before = try StorageTransfer.entries(mount.mountPoint)
    try WriteProbe.run(entry)
    #expect(try StorageTransfer.entries(mount.mountPoint) == before)
    #expect(actions.writeChecks(config: c).map(\.status) == [.pass])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func theWriteProbeCallsAFullImageFull() throws {
    let folder = try engineTemporaryDirectory()
    let (image, mountPoint) = (folder + "/small.dmg", folder + "/mount")
    try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
    func hdiutil(_ arguments: [String]) throws -> Bool {
        try SystemCommandRunner().run("/usr/bin/hdiutil", arguments: arguments, environment: [:]).succeeded
    }
    try #require(try hdiutil(["create", "-size", "20m", "-fs", "HFS+", "-volname", "Small", image]))
    try #require(try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mountPoint]))
    defer { _ = try? hdiutil(["detach", mountPoint, "-force"]) }
    let entry = try #require(MountActions().state.mounts().entry(at: mountPoint))
    try WriteProbe.run(entry)
    let file = open(mountPoint + "/big", O_WRONLY | O_CREAT, 0o600)
    for size in [1 << 20, 4096, 512] {
        let block = [UInt8](repeating: 7, count: size)
        while write(file, block, size) == size {}
    }
    close(file)
    let error = #expect(throws: CommandError.self) { try WriteProbe.run(entry) }
    #expect(error?.exitCode == WriteProbe.full, "\(String(describing: error))")
}

@Test func aMissingAgentFileIsNotPromisedForTheNextLogin() throws {
    let agent = LockedBox(FakeAgent())
    let world = try installedWorld(agent)
    agent.update { $0.loaded = false }
    try FileManager.default.removeItem(atPath: world.config.mountUserLaunchAgentPath)
    let lines = world.printed.filter { $0.contains("gent") }
    #expect(lines.count == 1)
    #expect(lines.first?.hasPrefix("FAIL Mount user LaunchAgent is missing: run macos-offload mounts repair --load") == true)
}

@Test func ejectOfAnAbsentDiskSaysThatItIsNotConnected() throws {
    let world = try installedWorld()
    try world.unplug()
    for dryRun in [true, false] {
        let error = #expect(throws: CommandError.self) { try world.actions.eject(config: world.config, dryRun: dryRun) }
        #expect(error?.exitCode == 69 && error?.message == "The SSD is not connected. There is nothing to eject.")
    }
}

/// The mount table has the answer. One query for each image made status take seconds.
@Test func statusAsksDiskutilNothingAboutMountedImages() throws {
    let world = try ComponentWorld()
    _ = try world.install()
    let before = world.runner.commands.count
    let checks = world.actions.mountChecks(config: world.config, scope: .user, includeLaunchd: false)
    let points = ManagedMounts.catalogue(config: world.config).map(\.mountPoint)
    #expect(world.attached.isEmpty == false)
    #expect(!world.runner.commands.dropFirst(before).contains { command in points.contains { command.contains("info \($0)") } })
    let answers = checks.filter { $0.label.hasSuffix("filesystem is APFS") || $0.label.hasSuffix("owners are enabled") }
    #expect(answers.count == world.attached.count * 2 && answers.allSatisfy { $0.status == .pass })
}
