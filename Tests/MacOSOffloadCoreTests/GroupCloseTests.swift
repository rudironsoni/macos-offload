import Foundation
import Testing
@testable import MacOSOffloadCore

/// Two images where the first one in the order stays busy until the second one is closed. One after
/// the other, the first one uses up its time.
private func linkedWorld() throws -> ComponentWorld {
    let world = LockedBox<ComponentWorld?>(nil)
    let made = try ComponentWorld { _, arguments in
        guard arguments.first == "eject", let world = world.value, let target = arguments.last else { return nil }
        let order = Components.mounts(ids: ["archives", "previews"], config: world.config).detachOrder
        guard target == order[0].mountPoint, world.state.isMounted(at: order[1].mountPoint) else { return nil }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "busy until \(order[1].id) is closed")
    }
    world.update { $0 = made }
    _ = try made.install(ComponentRequest(only: ["archives", "previews", "derived-data"]))
    try made.giveImagesASize()
    made.ejectPatience = 1
    return made
}

@Test func uninstallClosesTheImagesTogether() throws {
    let world = try linkedWorld()
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    #expect(world.attached.isEmpty && world.saved() == nil)
}

@Test func uninstallOfSomeComponentsClosesThemTogether() throws {
    let world = try linkedWorld()
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives", "previews"]), config: world.config, dryRun: false)
    #expect(world.attached == ["derived-data"] && world.saved()?.components == ["derived-data"])
}

@Test func compactClosesTheImagesTogether() throws {
    let world = try linkedWorld()
    _ = try world.actions.compact(config: world.config, only: ["archives", "previews"], dryRun: false, detach: true)
    #expect(world.attached == ["derived-data", "archives", "previews"])
}

@Test func sleepClosesTheImagesTogether() throws {
    let world = try linkedWorld()
    let agent = AgentLifecycle(config: world.config, actions: world.actions,
                               flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    try agent.sleep()
    #expect(world.attached.isEmpty)
    #expect(world.snapshot()?.lastSleep?.components["archives"] == "flushed and detached")
    #expect(world.snapshot()?.lastSleep?.components["previews"] == "flushed and detached")
}

/// The simulator folder is refused before the engine sees it. Its runtimes and Xcode stay too.
@Test(arguments: ["everything", "some"], [false, true]) func aRefusedSimulatorFolderKeepsWhatItNeeds(_ what: String, dryRun: Bool) throws {
    let world = try ComponentWorld()
    let ids = ["xcode-apps", "runtimes", "devices", "archives"]
    _ = try world.install(ComponentRequest(profile: .yolo, only: ids))
    // The user opened the image of the simulators somewhere else.
    let devices = Components.mounts(ids: ["devices"], config: world.config)[0]
    world.state.detach(devices)
    world.state.attachOther(devices.imagePath, at: "/Volumes/Devices")
    let result = world.actions.unmount(Components.mounts(ids: ids, config: world.config), dryRun: dryRun)
    #expect(result.failures.keys.sorted() == ["devices", "runtimes", "xcode-apps"])
    #expect((result.failures["runtimes"] as? CommandError)?.message == "a simulator folder that needs runtimes is still mounted")
    #expect((result.first as? CommandError)?.message.contains("/Volumes/Devices") == true)

    let error = #expect(throws: CommandError.self) {
        _ = try what == "some"
            ? world.actions.uninstall(components: ComponentRequest(only: ids.filter { $0 != "archives" }), config: world.config, dryRun: dryRun)
            : world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: dryRun)
    }
    #expect(error?.message.contains("/Volumes/Devices") == true)
    #expect(world.attached == ["xcode-apps", "runtimes"] + (dryRun ? ["archives"] : []))
}

/// The journal knows each image as soon as it is closed, and nothing that is still there.
@Test func theJournalOfAnUninstallNamesOnlyWhatWasClosed() throws {
    let world = try linkedWorld()
    world.ejectPatience = 0
    world.failEject = ["derived-data"]
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    let journal = try MountOperation.load(world.config)
    #expect(Set(journal.completed).isDisjoint(with: world.attached) && Set(journal.completed + world.attached) == ["archives", "previews", "derived-data"])
    #expect(FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath) && world.saved() != nil)
}

/// Restore copies between its images, so it closes one at a time, and tries a busy one again too.
@Test func restoreTriesABusyImageAgain() throws {
    let tries = LockedBox(0)
    let world = try ComponentWorld { _, arguments in
        guard arguments.first == "eject" else { return nil }
        tries.update { $0 += 1 }
        return tries.value < 3 ? ProcessResult(exitCode: 1, stdout: "", stderr: "busy") : nil
    }
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.ejectPatience = 2
    _ = try world.actions.restore(config: world.config, only: ["archives"], dryRun: false, freeBytes: { _ in .max })
    #expect(world.attached == ["previews"] && tries.value == 3)
}

/// More busy images than places at once must not use up the time of the idle ones behind them.
@Test func aBusyImageGivesItsPlaceAway() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "derived-data"]))
    let mounts = try ManagedMounts.installed(config: world.config).detachOrder
    world.failEject = [mounts[0].id]
    var engine = world.actions.release
    engine.width = 1
    let outcomes = engine.release(mounts, deadline: .now + .seconds(2), patience: .milliseconds(100))
    #expect(outcomes.filter { $0.error != nil }.map(\.id) == [mounts[0].id])
    #expect(world.attached == [mounts[0].id])
}
