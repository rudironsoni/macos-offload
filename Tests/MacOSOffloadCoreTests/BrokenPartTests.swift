import Foundation
import Testing
@testable import MacOSOffloadCore

private func world(_ ids: [String] = ["archives", "derived-data", "previews"]) throws -> ComponentWorld {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ids))
    return world
}

private func agent(_ world: ComponentWorld) -> AgentLifecycle {
    AgentLifecycle(config: world.config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
}

@Test func oneBrokenPartNeverStopsTheOthers() throws {
    let world = try world()
    let mounts = try ManagedMounts.installed(config: world.config)
    for broken in mounts {
        world.failAttach = []
        world.detachAll()
        world.failAttach = [broken.id]
        // What was made by 0.3.3 is writable, and the agent has to lock it although the part fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.mountPoint)
        let error = #expect(throws: CommandError.self) { try agent(world).reconcile() }
        #expect(error?.exitCode != 78, "it can work later")
        #expect(world.attached == mounts.map(\.id).filter { $0 != broken.id })
        #expect(world.snapshot()?.failures?.keys.sorted() == [broken.id])
        #expect(world.snapshot()?.failures?[broken.id]?.contains("attach failed for \(broken.id)") == true)
        #expect(world.snapshot()?.mountedIDs == world.attached)
        let mode = try FileManager.default.attributesOfItem(atPath: broken.mountPoint)[.posixPermissions] as? Int
        #expect(mode == 0o555)
    }
    world.failAttach = []
    try agent(world).reconcile()
    #expect(world.snapshot()?.state == .ready)
    #expect(world.snapshot()?.failures == nil)
}

@Test func theUserHasToActOnlyWhenEveryFailureNeedsIt() throws {
    let world = try world()
    let mounts = try ManagedMounts.installed(config: world.config)
    world.detachAll()
    // An image that is gone needs the user. A failed attach does not.
    try FileManager.default.removeItem(atPath: mounts[0].imagePath)
    let needsUser = #expect(throws: CommandError.self) { try agent(world).reconcile() }
    #expect(needsUser?.exitCode == 78)
    #expect(world.attached == mounts.dropFirst().map(\.id))
    world.detachAll()
    world.failAttach = [mounts[1].id]
    let mixed = #expect(throws: CommandError.self) { try agent(world).reconcile() }
    #expect(mixed?.exitCode != 78)
    #expect(world.snapshot()?.failures?.count == 2)
    #expect(world.attached == [mounts[2].id])
}

@Test func anInstallStillStopsAtTheFirstFailure() throws {
    let world = try world(["archives"])
    world.failAttach = ["derived-data"]
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["derived-data", "previews"])) }
    #expect(world.attached == ["archives"])
    #expect(world.saved()?.components == ["archives"])
}
