import Foundation
import Testing
@testable import MacOSOffloadCore

/// A first install of `archives` that stopped right after it moved the local folder aside.
private func interruptedInstall(_ world: ComponentWorld, kind: MountOperation.Kind = .install) throws -> (path: String, stage: String) {
    let config = world.config
    let mount = try #require(Components.mounts(ids: ["archives"], config: config).first)
    let fm = FileManager.default
    try fm.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
    var journal = try MountOperation(kind: kind, config: config, uuid: "local:" + config.root, previous: nil, mounts: [mount], table: [])
    let stage = journal.stage(mount)
    try fm.createDirectory(atPath: stage, withIntermediateDirectories: true)
    try "original".write(toFile: stage + "/marker", atomically: true, encoding: .utf8)
    journal.staged["archives"] = try StorageTransfer.info(stage)?.st_ino
    try journal.save(config)
    return (mount.mountPoint, stage)
}

private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

@Test func recoverSetsAFolderThatWasFilledAgainAside() throws {
    let world = try ComponentWorld()
    let (path, stage) = try interruptedInstall(world)
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try "new".write(toFile: path + "/marker", atomically: true, encoding: .utf8)

    let report = try world.actions.recover(config: world.config, dryRun: false).joined(separator: "\n")

    #expect(text(path + "/marker") == "original")
    #expect(try StorageTransfer.info(stage) == nil)
    let folder = (path as NSString).deletingLastPathComponent
    let aside = try #require(try FileManager.default.contentsOfDirectory(atPath: folder).first { $0.hasPrefix("Archives.new-") })
    #expect(text(folder + "/" + aside + "/marker") == "new")
    #expect(report.contains(folder + "/" + aside) && report.contains("original folder is back at \(path)"))
    // It is the user's data. No later install may clean it up.
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    #expect(world.actions.leftovers(of: mount, config: world.config).isEmpty)
    try MountOperation.requireClear(world.config)
}

@Test func recoverPutsTheOriginalsBackWithoutTheDiskAndAnInstallWorksLater() throws {
    let world = try ComponentWorld()
    let (path, _) = try interruptedInstall(world)
    try world.unplug()
    let plan = try world.actions.recover(config: world.config, dryRun: true)
    #expect(plan.contains { $0.contains("without the SSD") })
    #expect(try StorageTransfer.info(path) == nil)

    let report = try world.actions.recover(config: world.config, dryRun: false).joined(separator: "\n")
    #expect(text(path + "/marker") == "original")
    #expect(report.contains("on the SSD"))
    #expect(world.saved() == nil)
    try MountOperation.requireClear(world.config)
    #expect(try StorageTransfer.info(world.config.root) == nil)

    try world.plugIn()
    _ = try world.install(ComponentRequest(only: ["archives"]), localData: .backupOnly)
    #expect(world.attached == ["archives"])
}

@Test func recoverKeepsAnEarlierInstallWaitingForItsDisk() throws {
    let world = try installedWorld()
    try world.unplug()
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    var journal = try MountOperation(kind: .install, config: world.config, uuid: "local:" + world.config.root,
                                     previous: world.saved(), mounts: [mount], table: [])
    try FileManager.default.createDirectory(atPath: journal.stage(mount), withIntermediateDirectories: true)
    try "original".write(toFile: journal.stage(mount) + "/marker", atomically: true, encoding: .utf8)
    journal.staged["archives"] = try StorageTransfer.info(journal.stage(mount))?.st_ino
    try journal.save(world.config)
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(text(mount.mountPoint + "/marker") == "original")
    #expect(world.saved()?.components == ["archives"])
    #expect(world.snapshot()?.state == .waitingForVolume)
}

@Test(arguments: [MountOperation.Kind.uninstall, .restore])
func otherInterruptedOperationsStillNeedTheDisk(_ kind: MountOperation.Kind) throws {
    let world = try ComponentWorld()
    _ = try interruptedInstall(world, kind: kind)
    try world.unplug()
    let error = #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
    #expect(error?.exitCode == 69 && error?.message.contains("Connect the SSD") == true)
    #expect(try StorageTransfer.info(MountOperation.path(world.config)) != nil)
}

@Test func recoverWithoutTheDiskRefusesWhileOneOfItsImagesIsAttached() throws {
    let world = try ComponentWorld()
    _ = try interruptedInstall(world)
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    world.state.attach(mount)
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".away")
    #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
    #expect(try StorageTransfer.info(MountOperation.path(world.config)) != nil)
}

@Test func statusOfAnInterruptedOperationSaysWhatToRun() throws {
    let world = try installedWorld()
    try Data().write(to: URL(fileURLWithPath: MountOperation.path(world.config)))
    let line = "macos-offload mounts recover --root \(world.config.root) --home \(world.config.home)"
    #expect(world.printed.contains { $0.contains("interrupted") && $0.contains(line) })
}

// MARK: - an install without local data has no journal and goes forward

@Test func anInstallThatWasKilledSaysHowToGoOnAndRepairFinishesIt() throws {
    let world = try installedWorld()
    // What a kill between the record and the mounts leaves.
    world.detachAll()
    try FileManager.default.removeItem(atPath: world.config.mountUserLaunchAgentPath)
    try MountLifecycleFiles.write(snapshot: MountLifecycleSnapshot(state: .reconciling, rootPath: world.config.root,
        volumeUUID: nil, mountedIDs: []), config: world.config, fileManager: .default)
    #expect(world.printed.contains { $0.contains("interrupted") && $0.contains("macos-offload mounts repair") })
    _ = try world.actions.repair(config: world.config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false)
    #expect(world.attached == ["archives"])
    #expect(world.snapshot()?.state == .ready)
    #expect(FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
}

/// Kills the built tool at different moments of a real install. Temporary root and home only,
/// and never --load.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"), arguments: [0, 0.3, 1.0, 2.0])
func aKilledInstallIsFinishedByRepairAndRemovedByUninstall(_ delay: TimeInterval) throws {
    let tool = try #require(builtTool(), "macos-offload is not built next to the tests")
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let ids = ["archives", "previews"]
    let mounts = Components.mounts(ids: ids, config: c)
    defer { for mount in mounts { _ = try? actions.unmount(managedMount: mount, dryRun: false) } }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: tool)
    child.arguments = ["mounts", "install", "--only", ids.joined(separator: ","), "--scope", "user", "--root", c.root, "--home", c.home]
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    let end = Date() + 20
    while child.isRunning, Date() < end, !FileManager.default.fileExists(atPath: c.mountConfigurationPath) { usleep(2_000) }
    Thread.sleep(forTimeInterval: delay)
    let killed = child.isRunning
    kill(child.processIdentifier, SIGKILL)
    child.waitUntilExit()
    print("killed after \(delay) s while running: \(killed)")

    try MountOperation.requireClear(c)
    // hdiutil can still be at work for a moment after its parent is gone.
    var last: Error?
    for _ in 0..<20 {
        do { _ = try actions.repair(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false); last = nil; break }
        catch { last = error; Thread.sleep(forTimeInterval: 0.5) }
    }
    #expect(last == nil, "\(last.map(actions.describe) ?? "")")
    #expect(try actions.verifiedMountedIDs(mounts: mounts) == ids)
    _ = try actions.uninstall(config: c, scope: .user, unload: false, dryRun: false)
    #expect(try mounts.allSatisfy { try actions.state.attachments().attachments(of: $0.imagePath).isEmpty })
    #expect(!FileManager.default.fileExists(atPath: c.mountConfigurationPath))
}
