import Foundation
import Testing
@testable import MacOSOffloadCore

private func compactWorld(_ components: [String] = ["archives", "previews"], extra: @escaping EngineRunner.Handler = { _, _ in nil }) throws -> ComponentWorld {
    let world = try ComponentWorld(extra: extra)
    _ = try world.install(ComponentRequest(only: components))
    return world
}

private extension ComponentWorld {
    /// "eject archives", "compact archives", "attach archives", in the order they ran.
    var steps: [String] {
        let mounts = ManagedMounts.catalogue(config: config)
        return runner.commands.compactMap { command in
            guard let mount = mounts.first(where: { command.hasSuffix(" " + $0.mountPoint) || command.hasSuffix(" " + $0.imagePath) }) else { return nil }
            for verb in ["eject", "compact", "attach"] where command.contains(" \(verb) ") { return verb + " " + mount.id }
            return nil
        }
    }

    func compact(only: [String]? = nil, dryRun: Bool = false, detach: Bool = true) throws -> [String] {
        try actions.compact(config: config, only: only, dryRun: dryRun, detach: detach)
    }
}

@Test func compactDetachesTheChosenImageCompactsItAndMountsItAgain() throws {
    let world = try compactWorld()
    let before = world.steps.count
    let result = try world.compact(only: ["archives"])
    #expect(Array(world.steps.dropFirst(before)) == ["eject archives", "compact archives", "attach archives"])
    #expect(world.attached == ["archives", "previews"])
    #expect(result.count == 1 && result[0].contains("freed "))
    #expect(!world.runner.commands.contains { $0.contains("force") })
    #expect(world.check().lifecycle?.state == .ready)
}

@Test func compactWithoutTheFlagNamesItAndChangesNothing() throws {
    let world = try compactWorld()
    let before = world.steps
    let error = #expect(throws: CommandError.self) { try world.compact(detach: false) }
    #expect(error?.exitCode == 75 && error?.message.contains("macos-offload mounts compact --detach") == true)
    let plan = try world.compact(dryRun: true)
    #expect(plan.allSatisfy { $0.contains("detach") && $0.contains("mount") } && plan.count == 2)
    #expect(world.steps == before)
}

@Test func compactMountsAgainAfterAFailure() throws {
    let failing = LockedBox(false)
    let world = try compactWorld { _, args in
        failing.value && args.first == "compact" ? ProcessResult(exitCode: 2, stdout: "", stderr: "no space") : nil
    }
    failing.update { $0 = true }
    let error = #expect(throws: CommandError.self) { try world.compact() }
    #expect(error?.message.contains("no space") == true)
    #expect(world.attached == ["archives", "previews"])

    // One image that is in use puts the others back too.
    failing.update { $0 = false }
    world.failEject = ["previews"]
    #expect(throws: CommandError.self) { try world.compact() }
    #expect(world.attached == ["archives", "previews"])

    world.failEject = []
    failing.update { $0 = true }
    world.failAttach = ["archives"]
    let lost = #expect(throws: CommandError.self) { try world.compact(only: ["archives"]) }
    #expect(lost?.message.contains("macos-offload mounts repair") == true && lost?.message.contains("no space") == true)
}

@Test func compactRefusesAnImageInUseBeforeItDetachesAnything() throws {
    let place = LockedBox("")
    let world = try compactWorld { exe, _ in
        exe == "/usr/sbin/lsof" ? ProcessResult(exitCode: 0, stdout: "p111\nu501\nfcwd\nn" + place.value, stderr: "") : nil
    }
    place.update { $0 = world.config.mountArchivesMount }
    let before = world.steps
    let error = #expect(throws: CommandError.self) { try world.compact() }
    #expect(error?.exitCode == 75 && error?.message.contains("test (PID 111)") == true)
    #expect(world.steps == before)
}

@Test func compactRefusesWhileSimulatorsRun() throws {
    let world = try compactWorld(["devices"]) { exe, _ in
        exe == "/usr/bin/xcrun" ? ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios":[{"udid":"A","state":"Booted"}]}}"#, stderr: "") : nil
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: world.config.deviceMount)
    try Data().write(to: URL(fileURLWithPath: world.config.deviceMount + "/device_set.plist"))
    #expect(throws: CommandError.self) { try world.compact() }
    #expect(world.attached == ["devices"])
    #expect(!world.runner.commands.contains { $0.contains("eject") || $0.contains("shutdown") })
}

/// The agent waits for the lock. A detached image is no unplug and no conflict.
@Test func theAgentStaysQuietWhileAnImageIsCompacted() throws {
    let during = LockedBox<() -> Void>({})
    let world = try compactWorld { _, args in
        if args.first == "compact" { during.value() }
        return nil
    }
    let agent = AgentLifecycle(config: world.config, actions: world.actions,
                               flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    try agent.reconcile()
    let refused = LockedBox(false)
    during.update { $0 = { do { try agent.poll() } catch { refused.update { $0 = true } } } }
    _ = try world.compact(only: ["archives"])
    #expect(refused.value)
    try agent.reconcile()
    #expect(!world.runner.commands.contains { $0.contains("osascript") })
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aRealMountedImageIsCompactedAndMountedAgain() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: c).first)
    defer { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: [mount.id]))
    let (marker, big) = (mount.mountPoint + "/marker", mount.mountPoint + "/big")
    try "kept".write(toFile: marker, atomically: true, encoding: .utf8)
    #expect(FileManager.default.createFile(atPath: big, contents: Data((0..<60_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })))
    try SystemVolumeSyncer().sync(mountPoint: mount.mountPoint)
    try FileManager.default.removeItem(atPath: big)
    let result = try actions.compact(config: c, only: nil, dryRun: false, detach: true)
    #expect(result.first?.contains("freed ") == true)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "kept")
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    print("compact:", result)
}
