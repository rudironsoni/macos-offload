import Foundation
import Testing
@testable import MacOSOffloadCore

private extension ComponentWorld {
    var alerts: [String] { runner.commands.filter { $0.hasPrefix("/usr/bin/osascript ") } }

    /// The disk is gone, and its images stay listed as dead mounts.
    func pull() throws { try FileManager.default.moveItem(atPath: config.root, toPath: config.root + ".away") }
}

@Test func deadMountsThatWereForcedAwayAreAnnounced() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mounts = try ManagedMounts.installed(config: world.config)
    let actions = MountActions(runner: world.runner, state: world.state, probe: StaticMountProbe(dead: Set(mounts.map(\.mountPoint))))
    let agent = AgentLifecycle(config: world.config, actions: actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    try world.pull()
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(world.attached.isEmpty)
    #expect(world.alerts.count == 1)
    #expect(world.alerts.first?.contains("The last changes in archives may be lost. Next time eject the SSD first.") == true)

    // The next pull finds nothing that was mounted.
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(world.alerts.count == 1)
}

/// The agent is quiet for a minute after its start and after a wake. An SSD that is back by then is no news,
/// but what was lost is.
@Test func aLossIsAnnouncedAlsoWhenTheDiskReturnsInTheQuietTime() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mount = try #require(try ManagedMounts.installed(config: world.config).first)
    world.probe = StaticMountProbe(dead: [mount.mountPoint])
    let agent = AgentLifecycle(config: world.config, actions: world.actions,
                               flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 60)
    try world.pull()
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(world.attached.isEmpty && world.alerts.isEmpty)
    try FileManager.default.moveItem(atPath: world.config.root + ".away", toPath: world.config.root)
    try agent.reconcile()
    #expect(world.alerts.count == 1, "\(world.alerts)")
    #expect(world.alerts.first?.contains("The last changes in archives may be lost.") == true)
}

/// A program can make the folder again where the disk was, or another disk takes its place.
@Test func deadMountsAreReleasedAlsoWhenAnotherVolumeIsAtThePathOfTheDisk() throws {
    let uuid = LockedBox("AAAA-1111")
    let world = try ComponentWorld { _, arguments in
        guard arguments.starts(with: ["info", "-plist"]) else { return nil }
        // The lookup by UUID finds nothing: the disk is gone.
        return arguments.last == "AAAA-1111" ? ProcessResult(exitCode: 1, stdout: "", stderr: "") : diskInfo(["VolumeUUID": uuid.value, "FilesystemType": "apfs"])
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mounts = try ManagedMounts.installed(config: world.config)
    let probe = StaticMountProbe(dead: Set(mounts.map(\.mountPoint)))
    let agent = AgentLifecycle(config: world.config, actions: MountActions(runner: world.runner, state: world.state, probe: probe),
                               flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    try world.pull()
    try FileManager.default.createDirectory(atPath: world.config.root + "/Tools", withIntermediateDirectories: true)
    uuid.update { $0 = "FFFF-9999" }
    let error = #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(error?.message.contains("UUID mismatch") == true)
    #expect(world.attached.isEmpty)
    #expect(world.alerts.contains { $0.contains("The last changes in archives may be lost.") }, "\(world.alerts)")
}

/// On a busy Mac diskutil can take too long. That says nothing about which disk is there.
@Test func aDiskThatMacOSDoesNotNameInTimeIsNotAnotherDisk() throws {
    let slow = LockedBox(false)
    let world = try ComponentWorld { _, arguments in
        guard arguments.starts(with: ["info", "-plist"]) else { return nil }
        return slow.value ? ProcessResult(exitCode: 124, stdout: "", stderr: "timed out")
            : diskInfo(["VolumeUUID": "AAAA-1111", "FilesystemType": "apfs"])
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    slow.update { $0 = true }
    let error = #expect(throws: CommandError.self) { _ = try world.actions.reconcile(config: world.config, dryRun: false) }
    #expect(error?.exitCode == 69)
    #expect(error?.message.contains("cannot determine external volume UUID") == true, "\(error?.message ?? "")")
    #expect(MountLifecycleFiles.loadSnapshot(config: world.config, fileManager: .default)?.state != .blockedWrongVolume)
    #expect(world.attached == ["archives"])
}

/// A disk that goes away can fail that question too, and its dead folders must not stay.
@Test func deadFoldersAreReleasedAlsoWhenMacOSDoesNotNameTheDisk() throws {
    let slow = LockedBox(false)
    let world = try ComponentWorld { _, arguments in
        guard arguments.starts(with: ["info", "-plist"]) else { return nil }
        return slow.value ? ProcessResult(exitCode: 124, stdout: "", stderr: "timed out")
            : diskInfo(["VolumeUUID": "AAAA-1111", "FilesystemType": "apfs"])
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let probe = StaticMountProbe(dead: Set(try ManagedMounts.installed(config: world.config).map(\.mountPoint)))
    try world.pull()
    try FileManager.default.createDirectory(atPath: world.config.root, withIntermediateDirectories: true)
    slow.update { $0 = true }
    let actions = MountActions(runner: world.runner, state: world.state, probe: probe)
    #expect(throws: CommandError.self) { _ = try actions.reconcile(config: world.config, dryRun: false) }
    #expect(world.attached.isEmpty)
}

/// A disk that macOS shows under a new path keeps its images alive.
@Test func liveMountsStayWhenAnotherVolumeIsAtThePathOfTheDisk() throws {
    let wrong = LockedBox(false)
    let world = try ComponentWorld { _, arguments in
        guard wrong.value, arguments.first == "info" else { return nil }
        return diskInfo(["VolumeUUID": "FFFF-9999", "FilesystemType": "apfs"])
    }
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    try world.pull()
    try FileManager.default.createDirectory(atPath: world.config.root, withIntermediateDirectories: true)
    wrong.update { $0 = true }
    let error = #expect(throws: CommandError.self) { _ = try world.actions.reconcile(config: world.config, dryRun: false) }
    #expect(error?.message.contains("UUID mismatch") == true)
    #expect(Set(world.attached) == ["archives", "previews"])
    #expect(!world.runner.commands.contains { $0.contains("eject") })
}

@Test func partsThatStayAwayAfterTheDiskCameBackAreAnnouncedOnce() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.detachAll()
    world.failAttach = ["previews"]
    let context = MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(),
                                    flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), retryDelays: [0.05, 0.05, 0.05])
    context.trigger()
    waitFor("an alert") { !world.alerts.isEmpty }
    Thread.sleep(forTimeInterval: 0.6)
    #expect(world.alerts.count == 1)
    #expect(world.alerts.first?.contains("The SSD is connected, but previews cannot be mounted") == true, "\(world.alerts)")
    #expect(world.alerts.first?.contains("macos-offload mounts status") == true)
}

func waitFor(_ what: String, _ seconds: TimeInterval = 20, _ condition: () -> Bool) {
    let end = Date() + seconds
    // Asked once more after it was true, a lock can be taken again.
    var isTrue = condition()
    while !isTrue, Date() < end {
        usleep(20_000)
        isTrue = condition()
    }
    #expect(isTrue, "\(what)")
}

@Test func statusSaysWhenOnlyTheEjectCommandWorks() throws {
    let agent = LockedBox(FakeAgent())
    let world = try installedWorld(agent)
    func detail(_ label: String) -> String { world.check().checks.first { $0.label == label }?.detail ?? "" }
    try FileManager.default.removeItem(atPath: AgentRecord.path(world.config))
    #expect(detail("Mount agent is another version").contains("Until then eject the SSD with macos-offload eject, not with Finder"))
    agent.update { $0.loaded = false }
    #expect(detail("Mount agent is running").contains("Until then eject the SSD with macos-offload eject, not with Finder"))
}
