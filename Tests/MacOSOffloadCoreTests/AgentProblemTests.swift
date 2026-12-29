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
