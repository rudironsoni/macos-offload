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
