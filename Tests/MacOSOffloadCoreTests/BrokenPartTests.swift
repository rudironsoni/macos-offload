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

/// The simulators are there again although another part is not.
@Test(arguments: ["devices", "test-devices"])
func aBrokenPartDoesNotKeepSimulatorsFromBeforeAPullAlive(_ id: String) throws {
    let booted = LockedBox(true)
    let world = try ComponentWorld { exe, args in
        guard exe == "/usr/bin/xcrun" else { return nil }
        if args.contains("shutdown") { booted.update { $0 = false } }
        if args.contains("runtimes") { return ProcessResult(exitCode: 0, stdout: #"{"runtimes":[]}"#, stderr: "") }
        let state = booted.value ? "Booted" : "Shutdown"
        return ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios1":[{"udid":"A","state":"\#(state)"}]}}"#, stderr: "")
    }
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", id]))
    let set = try #require(ManagedMounts.installed(config: world.config).first { $0.id == id }).mountPoint
    let agent = agent(world)
    try agent.reconcile()
    func shutdowns() -> [String] { world.runner.commands.filter { $0.contains(" shutdown ") } }
    #expect(shutdowns().isEmpty)

    world.detachAll()
    world.failAttach = ["archives"]
    world.onAttach = {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: set)
        FileManager.default.createFile(atPath: set + "/device_set.plist", contents: Data())
    }
    let error = #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(error?.message.contains("archives") == true)
    #expect(world.attached == [id])
    #expect(shutdowns() == ["/usr/bin/xcrun simctl --set \(set) shutdown A"])
    // A simulator that the user starts later is none of these.
    booted.update { $0 = true }
    _ = try? agent.reconcile()
    try? agent.poll()
    #expect(shutdowns().count == 1)
}

/// CoreSimulator sees a runtime that came back only after a new attach of the devices.
@Test(arguments: [true, false])
func aBrokenPartDoesNotStopTheCheckOfTheRuntimes(byPoll: Bool) throws {
    let available = LockedBox(true)
    let world = try ComponentWorld { exe, args in
        guard exe == "/usr/bin/xcrun" else { return nil }
        if args.contains("runtimes") {
            return ProcessResult(exitCode: 0, stdout: #"{"runtimes":[{"identifier":"ios","isAvailable":\#(available.value)}]}"#, stderr: "")
        }
        return ProcessResult(exitCode: 0, stdout: #"{"devices":{}}"#, stderr: "")
    }
    _ = try world.install(ComponentRequest(only: ["archives", "devices"]))
    let set = world.config.deviceMount
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: set)
    FileManager.default.createFile(atPath: set + "/device_set.plist", contents: Data())
    let archives = try #require(ManagedMounts.installed(config: world.config).first { $0.id == "archives" })
    world.state.detach(archives)
    world.failAttach = ["archives"]
    let agent = agent(world)
    func look() { if byPoll { try? agent.poll() } else { _ = try? agent.reconcile() } }
    _ = try? agent.reconcile()
    available.update { $0 = false }
    look()
    available.update { $0 = true }
    look()
    #expect(world.runner.commands.filter { $0.contains("eject") } == ["/usr/sbin/diskutil eject \(set)"])
}

/// Without the SSD there is nothing to ask, and no reason to mount.
@Test func aPollWithoutTheDiskStaysQuiet() throws {
    let world = try world(["archives", "devices"])
    let agent = agent(world)
    try agent.reconcile()
    world.detachAll()
    let before = world.runner.commands.count
    try agent.poll()
    #expect(!world.runner.commands.dropFirst(before).contains { $0.contains("xcrun") || $0.contains("diskutil") })
}
