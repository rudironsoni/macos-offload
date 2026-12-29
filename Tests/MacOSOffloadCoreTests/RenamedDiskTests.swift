import Foundation
import Testing
@testable import MacOSOffloadCore

/// An install on a pretend volume that can get another name while its images are mounted. macOS
/// then still lists the images below the old path.
private struct RenamedWorld {
    let old: StorageConfig
    let new: StorageConfig
    let state = LiveState()
    let runner: EngineRunner
    let volume: LockedBox<String>
    let uuid: String
    var actions: MountActions { MountActions(runner: runner, state: state, reserve: SpaceReserve(freeBytes: { _ in 0 }), probe: StaticMountProbe()) }
    var mounts: [ManagedMount] { Components.mounts(ids: ["archives", "previews"], config: old) }
    var attaches: Int { runner.commands.filter { $0.contains("image attach") }.count }

    init(uuid: String = "AAAA-1111") throws {
        self.uuid = uuid
        let (first, second, home) = (try engineTemporaryDirectory(), try engineTemporaryDirectory(), try engineTemporaryDirectory())
        try FileManager.default.removeItem(atPath: second)
        old = StorageConfig(root: first + "/offload", home: home)
        new = StorageConfig(root: second + "/offload", home: home)
        let place = LockedBox(first)
        volume = place
        let (state, configs) = (state, [old, new])
        runner = EngineRunner { executable, arguments in
            guard executable == "/usr/sbin/diskutil", let target = arguments.last else { return nil }
            if arguments.first == "info" {
                return diskInfo(["VolumeUUID": uuid, "MountPoint": target == uuid ? place.value : "/"])
            }
            let all = configs.flatMap { ManagedMounts.catalogue(config: $0) }
            if arguments.starts(with: ["image", "attach"]) { all.filter { $0.imagePath == target }.forEach(state.attach) }
            if arguments.first == "eject" { all.filter { $0.mountPoint == target }.forEach(state.detach) }
            return nil
        }
        for mount in mounts { try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true) }
        try MountLifecycleFiles.write(
            configuration: MountConfiguration(rootPath: old.root, volumeUUID: uuid, volumeRelativePath: "offload", components: ["archives", "previews"]),
            config: old, fileManager: .default
        )
        _ = try actions.reconcile(config: old, dryRun: false)
        try #require(attaches == 2)
    }

    func rename() throws {
        let target = (new.root as NSString).deletingLastPathComponent
        try FileManager.default.moveItem(atPath: volume.value, toPath: target)
        volume.update { $0 = target }
    }

    func snapshot() -> MountLifecycleSnapshot? { MountLifecycleFiles.loadSnapshot(config: old, fileManager: .default) }

    func editSnapshot(_ change: (inout [String: Any]) -> Void) throws {
        let file = URL(fileURLWithPath: old.mountStatePath)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: file)
    }
}

@Test func aRenamedDiskKeepsItsMountedImages() throws {
    let world = try RenamedWorld()
    try world.rename()
    // Twice: the first one writes a new state, and the second one reads it.
    for _ in 0..<2 { _ = try world.actions.reconcile(config: world.old, dryRun: false) }
    #expect(world.snapshot()?.state == .ready && world.snapshot()?.rootPath == world.new.root)
    #expect(world.attaches == 2 && !world.runner.commands.contains { $0.contains("eject") })
    #expect(!world.actions.status(config: world.old, scope: .user).checks.contains { $0.status == .fail && $0.label.contains("uses configured") })

    let config = world.actions.effectiveConfig(world.old)
    let flushed = try MountFlusher(state: world.state, syncer: RecordingSyncer()).flush(config: config)
    #expect(flushed.map(\.path) == world.mounts.map(\.mountPoint) + [world.new.root])
    let outcomes = try world.actions.release.release(ManagedMounts.installed(config: config), deadline: .now + .seconds(2))
    #expect(outcomes.count == 2 && outcomes.allSatisfy { $0.error == nil })
    #expect(try world.state.attachments().isEmpty)
}

/// The saved list says where the SSD is. Without it the last known place still counts for saving.
@Test func theImagesOfARenamedDiskAreSavedWithoutTheSavedList() throws {
    let world = try RenamedWorld()
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    try FileManager.default.removeItem(atPath: world.old.mountConfigurationPath)
    let flushed = try MountFlusher(state: world.state, syncer: RecordingSyncer()).flush(config: world.actions.savingConfig(world.old))
    #expect(flushed.map(\.path) == world.mounts.map(\.mountPoint) + [world.new.root])
}

/// A byte copy has the same UUID, and a lookup by UUID can name either of the two.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aCopyOfTheDiskIsNeverTakenForTheDisk() throws {
    let runner = SystemCommandRunner()
    let work = try engineTemporaryDirectory()
    let places = ["disk", "copy"].map { work + "/" + $0 }
    @discardableResult func hdiutil(_ arguments: String...) throws -> Bool {
        try runner.run("/usr/bin/hdiutil", arguments: arguments, environment: [:]).succeeded
    }
    func attach(_ place: String) throws { try #require(try hdiutil("attach", "-quiet", "-nobrowse", "-mountpoint", place, place + ".sparseimage")) }
    func detach() { for place in places where (try? SystemMountState().mounts().entry(at: place)) != nil { _ = try? hdiutil("detach", "-quiet", place) } }
    defer {
        detach()
        for place in places { try? FileManager.default.removeItem(atPath: place + ".sparseimage") }
    }
    for place in places { try FileManager.default.createDirectory(atPath: place, withIntermediateDirectories: true) }
    try #require(try hdiutil("create", "-quiet", "-size", "200m", "-type", "SPARSE", "-fs", "APFS", "-volname", "Same", places[0] + ".sparseimage"))
    try attach(places[0])
    let config = StorageConfig(root: places[0] + "/offload", home: try engineTemporaryDirectory())
    try FileManager.default.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    let uuid = try #require(try VolumeInfo.read(places[0], runner: runner)?.VolumeUUID)
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: uuid, volumeRelativePath: "offload",
        components: ["archives"]), config: config, fileManager: .default)
    detach()
    try FileManager.default.copyItem(atPath: places[0] + ".sparseimage", toPath: places[1] + ".sparseimage")
    for order in [places, places.reversed()] {
        for place in order { try attach(place) }
        #expect(try VolumeInfo.read(places[1], runner: runner)?.VolumeUUID == uuid)
        #expect(MountActions().effectiveConfig(config).root == config.root, "attached first: \(order[0])")
        #expect(try MountActions().resolvedConfig(config).root == config.root, "attached first: \(order[0])")
        detach()
    }
}

@Test func theOldPlaceIsForgottenWhenNoImageUsesIt() throws {
    let world = try RenamedWorld()
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    #expect(try String(contentsOfFile: world.old.mountStatePath, encoding: .utf8).replacingOccurrences(of: "\\/", with: "/").contains(world.old.root))
    Components.mounts(ids: ["archives", "previews"], config: world.new).forEach(world.state.close)
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    #expect(try !String(contentsOfFile: world.old.mountStatePath, encoding: .utf8).replacingOccurrences(of: "\\/", with: "/").contains(world.old.root))
    #expect(world.attaches == 4)
}

/// Between the rename and the next reconcile the agent can write other states.
@Test(arguments: [MountLifecycleState.waitingForVolume, .failed, .sleeping])
func theOldPlaceStaysKnownThroughOtherStates(_ state: MountLifecycleState) throws {
    let world = try RenamedWorld()
    try world.rename()
    let uuid = state == .sleeping ? "AAAA-1111" : nil
    try world.actions.writeLifecycleSnapshot(
        snapshot: MountLifecycleSnapshot(state: state, rootPath: world.old.root, volumeUUID: uuid, mountedIDs: []), config: world.old
    )
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    #expect(world.snapshot()?.state == .ready && world.attaches == 2)
}

/// A state that an older version wrote has only the root of the last reconcile.
@Test func aRenameRightAfterAnUpdateIsUnderstood() throws {
    let world = try RenamedWorld()
    try world.editSnapshot { $0["attachedRoots"] = nil }
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    #expect(world.snapshot()?.state == .ready && world.attaches == 2)
}

@Test(arguments: ["no state", "another volume", "the old place exists"])
func anImageBelowAnUnprovenOldPathIsNotOurs(_ reason: String) throws {
    let world = try RenamedWorld()
    try world.rename()
    switch reason {
    case "no state": try FileManager.default.removeItem(atPath: world.old.mountStatePath)
    case "another volume":
        try world.editSnapshot {
            $0["volumeUUID"] = "BBBB-2222"
            $0["attachedRoots"] = ["volumeUUID": "BBBB-2222", "paths": [world.old.root]]
        }
    default: try FileManager.default.createDirectory(atPath: world.old.root, withIntermediateDirectories: true)
    }
    let error = #expect(throws: CommandError.self) { try world.actions.reconcile(config: world.old, dryRun: false) }
    #expect(error?.exitCode == 78 && error?.message.contains("different backend") == true && error?.message.contains("renamed") == true)
    let mounts = try ManagedMounts.installed(config: world.actions.effectiveConfig(world.old))
    #expect(world.actions.release.release(mounts, deadline: .now + .seconds(2)).allSatisfy { $0.error?.exitCode == 78 })
    #expect(try world.state.attachments().count == 2 && !world.runner.commands.contains { $0.contains("eject") })
}

@Test func aDeadMountBelowTheOldPathIsNotOurs() throws {
    let world = try RenamedWorld()
    try world.rename()
    var release = world.actions.release
    release.probe = StaticMountProbe(dead: Set(world.mounts.map(\.mountPoint)))
    let mounts = try ManagedMounts.installed(config: world.actions.effectiveConfig(world.old))
    #expect(release.release(mounts, deadline: .now + .seconds(2)).allSatisfy { $0.error?.exitCode == 78 })
    #expect(try world.state.attachments().count == 2)
}

/// The images got attached while the disk had another name. The quick check of the tools must know that too.
@Test func aDiskThatHasItsFirstNameAgainKeepsItsImages() throws {
    // That check asks macOS, not diskutil.
    let place = URL(fileURLWithPath: try engineTemporaryDirectory())
    let uuid = try #require(try place.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
    let world = try RenamedWorld(uuid: uuid)
    let first = world.volume.value
    world.mounts.forEach(world.state.close)
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    try #require(try world.state.attachments().allSatisfy { $0.imagePath.hasPrefix(world.new.root) })
    try FileManager.default.moveItem(atPath: world.volume.value, toPath: first)
    world.volume.update { $0 = first }
    let saved = try #require(try MountLifecycleFiles.loadConfiguration(config: world.old, fileManager: .default))
    try #require(try world.actions.isSavedRoot(world.old, saved))
    for config in [try world.actions.quickConfig(world.old), world.actions.effectiveConfig(world.old)] {
        #expect(try world.actions.verifiedMountedIDs(mounts: ManagedMounts.installed(config: config)) == ["archives", "previews"])
    }
}

/// An install that adds previews stops after its image was mounted. The rename comes before the recovery.
@Test(arguments: ["the saved root", "the new root"])
func anInterruptedInstallCanBeUndoneAfterARename(_ given: String) throws {
    let world = try RenamedWorld()
    let previews = try #require(world.mounts.first { $0.id == "previews" })
    let previous = MountConfiguration(rootPath: world.old.root, volumeUUID: "AAAA-1111", volumeRelativePath: "offload", components: ["archives"])
    let journal = try MountOperation(kind: .install, config: world.old, uuid: "AAAA-1111", previous: previous, mounts: [previews], table: [])
    try journal.save(world.old)
    try world.rename()

    let config = given == "the new root" ? world.new : world.old
    _ = try world.actions.recover(config: config, dryRun: false)
    #expect(try world.state.attachments().map(\.imagePath) == [world.old.mountArchivesImage])
    try MountOperation.requireClear(world.old)
    #expect(world.snapshot()?.state == .ready && world.snapshot()?.mountedIDs == ["archives"])
    #expect(try MountLifecycleFiles.loadConfiguration(config: world.old, fileManager: .default)?.components == ["archives"])
}

@Test func recoverRefusesAnImageBelowAnUnprovenOldPath() throws {
    let world = try RenamedWorld()
    let previews = try #require(world.mounts.first { $0.id == "previews" })
    let previous = MountConfiguration(rootPath: world.old.root, volumeUUID: "AAAA-1111", volumeRelativePath: "offload", components: ["archives"])
    try MountOperation(kind: .install, config: world.old, uuid: "AAAA-1111", previous: previous, mounts: [previews], table: []).save(world.old)
    try world.rename()
    try FileManager.default.removeItem(atPath: world.old.mountStatePath)
    let error = #expect(throws: CommandError.self) { try world.actions.recover(config: world.old, dryRun: false) }
    #expect(error?.message.contains("different backend") == true)
    #expect(try world.state.attachments().count == 2 && StorageTransfer.info(MountOperation.path(world.old)) != nil)

    let elsewhere = StorageConfig(root: try engineTemporaryDirectory(), home: world.old.home)
    let refused = #expect(throws: CommandError.self) { try world.actions.recover(config: elsewhere, dryRun: false) }
    #expect(refused?.message.contains("incorrect root") == true)
}

@Test(arguments: ["old root", "new root"], [true, false])
func aComponentCanBeRemovedAfterARename(_ given: String, _ dryRun: Bool) throws {
    let world = try RenamedWorld()
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    let config = given == "new root" ? world.new : world.old
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: config, dryRun: dryRun)
    #expect(try world.state.attachments().count == (dryRun ? 2 : 1))
    try MountOperation.requireClear(world.old)
}

/// The other order: the disk has a new name, and then the images get attached.
@Test(arguments: [true, false])
func aPlanAfterARenameIsTheSameAsTheRemoval(_ dryRun: Bool) throws {
    let world = try RenamedWorld()
    world.mounts.forEach(world.state.close)
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    let lines = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.old, dryRun: dryRun)
    #expect(lines.contains { $0.contains("eject") })
}

@Test(arguments: ["old root", "new root"])
func everythingCanBeRemovedAfterARename(_ given: String) throws {
    let world = try RenamedWorld()
    try world.rename()
    _ = try world.actions.reconcile(config: world.old, dryRun: false)
    let config = given == "new root" ? world.new : world.old
    _ = try world.actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    #expect(try world.state.attachments().isEmpty)
    try MountOperation.requireClear(world.old)
}

/// A real rename under mounted images. The volume needs a place in /Volumes: only there macOS moves the mount.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aRealDiskCanGetAnotherNameWhileItIsInUse() throws {
    let runner = SystemCommandRunner()
    let name = "OffRename" + UUID().uuidString.prefix(6)
    let (disk, renamed) = (try engineTemporaryDirectory() + "/disk.sparseimage", name + "New")
    func run(_ tool: String, _ arguments: String...) throws {
        let result = try runner.run(tool, arguments: arguments, environment: [:])
        try #require(result.succeeded, "\(arguments.joined(separator: " ")): \(result.stderr)")
    }
    let config = StorageConfig(root: "/Volumes/\(name)/offload", home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let ids = ["archives", "previews"]
    let mounts = Components.mounts(ids: ids, config: config)
    defer {
        // Only our own temporary mount points.
        for mount in mounts where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil { try? run("/usr/bin/hdiutil", "detach", mount.mountPoint) }
        for volume in [name, renamed] where (try? actions.state.mounts().entry(at: "/Volumes/" + volume)) != nil {
            try? run("/usr/bin/hdiutil", "detach", "/Volumes/" + volume)
        }
        try? FileManager.default.removeItem(atPath: disk)
    }
    try run("/usr/bin/hdiutil", "create", "-quiet", "-size", "10g", "-type", "SPARSE", "-fs", "APFS", "-volname", name, disk)
    try run("/usr/bin/hdiutil", "attach", "-nobrowse", "-owners", "on", disk)
    try FileManager.default.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: ComponentRequest(only: ids))

    try run("/usr/sbin/diskutil", "rename", "/Volumes/" + name, renamed)
    let new = "/Volumes/\(renamed)/offload"
    try #require(try actions.state.attachments().attachments(under: "/Volumes/" + name).count == 2)
    let result = try actions.reconcile(config: config, dryRun: false)
    #expect(result.filter { $0.hasPrefix("already mounted") }.count == 2)
    let snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)
    #expect(snapshot?.state == .ready && snapshot?.rootPath == new && snapshot?.mountedIDs.sorted() == ids)

    let flushed = try MountFlusher().flush(config: actions.effectiveConfig(config))
    #expect(flushed.map(\.path) == mounts.map(\.mountPoint) + [new] && flushed.allSatisfy { $0.error == nil })
    _ = try actions.uninstall(components: ComponentRequest(only: ["archives"]), config: StorageConfig(root: new, home: config.home), dryRun: false)
    #expect(try actions.state.attachments().attachments(under: "/Volumes/" + name).count == 1)
    // An install that added previews and stopped after its image was mounted.
    let saved = try #require(try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default))
    let mount = try #require(mounts.first { $0.id == "previews" })
    try MountOperation(kind: .install, config: config, uuid: saved.volumeUUID, previous: saved, mounts: [mount], table: []).save(config)
    _ = try actions.recover(config: config, dryRun: false)
    #expect(try actions.state.attachments().attachments(under: "/Volumes/" + name).isEmpty)
}
