import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private func compactWorld(_ components: [String] = ["archives", "previews"], extra: @escaping EngineRunner.Handler = { _, _ in nil }) throws -> ComponentWorld {
    let world = try ComponentWorld(extra: extra)
    _ = try world.install(ComponentRequest(only: components))
    try world.giveImagesASize()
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

/// Without a path lsof lists every program of the Mac, and then all of them would be in the way.
@Test func compactOfImagesThatAreNotMountedDisturbsNobody() throws {
    let world = try compactWorld { exe, args in
        guard exe == "/usr/sbin/lsof" else { return nil }
        let isEverything = !args.contains { $0.hasPrefix("/") }
        return ProcessResult(exitCode: 0, stdout: isEverything ? "p111\nu501\nfcwd\nn/" : "", stderr: "")
    }
    for mount in Components.mounts(ids: ["archives", "previews"], config: world.config) {
        _ = try world.actions.unmount(managedMount: mount, dryRun: false)
    }
    #expect(world.attached.isEmpty)
    #expect(try world.compact().filter { $0.hasPrefix("compacted ") }.count == 2)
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

/// A compact can take hours, and the agent cannot flush without the lock.
@Test func imagesThatStayMountedAreSavedWhileAnotherOneIsCompacted() throws {
    let syncer = RecordingSyncer()
    let place = LockedBox("")
    let world = try compactWorld { _, args in
        guard args.first == "compact" else { return nil }
        let end = ContinuousClock.now + .seconds(5)
        while !syncer.synced.contains(place.value), .now < end { usleep(5_000) }
        return nil
    }
    let previews = Components.mounts(ids: ["previews"], config: world.config)[0].mountPoint
    place.update { $0 = previews }
    var actions = world.actions
    actions.syncer = syncer
    actions.saveInterval = 0.01
    _ = try actions.compact(config: world.config, only: ["archives"], dryRun: false, detach: true)
    #expect(syncer.synced.contains(previews))
    // Nothing may have a volume open when images are closed or the SSD is ejected later.
    let count = syncer.synced.count
    usleep(50_000)
    #expect(syncer.synced.count == count)
    #expect(!syncer.synced.contains(world.config.mountArchivesMount))
}

// MARK: - the size comes back

private func capacity(_ image: String) throws -> Int64 {
    let data = try Data(contentsOf: URL(fileURLWithPath: image + "/Info.plist"))
    let info = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    return try #require(info["size"] as? Int64)
}

/// What the volume in a fake image has.
private func volumeSize(_ image: String) throws -> Int64 {
    let data = try Data(contentsOf: URL(fileURLWithPath: image + "/Info.plist"))
    let info = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    return try #require(info["volume"] as? Int64)
}

/// What a real mounted volume has. The size of its image can say something else.
private func mountedSize(_ path: String) throws -> UInt64 {
    var info = statfs()
    try #require(statfs(path, &info) == 0)
    return info.f_blocks * UInt64(info.f_bsize)
}

/// Compact on its own gives almost nothing back. The image has to be small for a moment.
@Test func compactShrinksTheImageFirstAndPutsTheSameSizeBack() throws {
    let journals = LockedBox<[(step: String, size: Int64?)]>([])
    let home = LockedBox<ComponentWorld?>(nil)
    let world = try compactWorld { _, args in
        guard let world = home.value, args.contains("resize") || args.first == "compact" else { return nil }
        let journal = try? JSONDecoder().decode(MountOperation.self, from: Data(contentsOf: URL(fileURLWithPath: MountOperation.path(world.config))))
        journals.update { $0.append((args.first == "compact" ? "compact" : args[3], journal?.sizes?["archives"]?.bytes)) }
        if args.first == "compact" { unlink(world.config.mountArchivesImage + "/band") }
        return nil
    }
    home.update { $0 = world }
    let image = world.config.mountArchivesImage
    #expect(FileManager.default.createFile(atPath: image + "/band", contents: Data(count: 5_000_000)))
    let result = try world.compact(only: ["archives"])
    let size = ComponentWorld.capacity
    #expect(journals.value.map(\.step) == ["min", "compact", "\(size)"])
    // The old size was saved before the first change.
    #expect(journals.value.allSatisfy { $0.size == size })
    #expect(try capacity(image) == size)
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    #expect(result.first?.contains("freed " + DiskUsage.text(5_001_216)) == true || result.first?.contains("freed " + DiskUsage.text(5_000_000)) == true)
    #expect(world.attached == ["archives", "previews"])
}

@Test func compactResizesWithHdiutilBeforeMacOS26() throws {
    let place = LockedBox("")
    let world = try compactWorld { exe, args in
        guard !place.value.isEmpty else { return nil }
        if exe == "/usr/sbin/diskutil", args.contains("--help") { return ProcessResult(exitCode: 1, stdout: "", stderr: "") }
        guard exe == "/usr/bin/hdiutil", args.first == "resize" else { return nil }
        if args.contains("-limits") {
            let limits: [String: Any] = ["content-length": 419_430_400,
                                         "subcontent-list": [["content-hint": "Apple_APFS", "can-trigger-image-resize": true, "content-length": 419_020_720]]]
            let data = try? PropertyListSerialization.data(fromPropertyList: limits, format: .xml, options: 0)
            return ProcessResult(exitCode: 0, stdout: String(decoding: data ?? Data(), as: UTF8.self), stderr: "")
        }
        try? writeCapacity(args[2] == "min" ? 600_000_000 : args[2] == "419020720" ? ComponentWorld.capacity : 1, of: place.value)
        return nil
    }
    ManagedMounts.catalogue(config: world.config).forEach(world.state.close)
    place.update { $0 = world.config.mountArchivesImage }
    _ = try world.compact(only: ["archives"], detach: false)
    let resizes = world.runner.commands.filter { $0.contains(" resize ") && !$0.contains("-limits") }
    let image = world.config.mountArchivesImage
    #expect(resizes == ["/usr/bin/hdiutil resize -sectors min \(image)", "/usr/bin/hdiutil resize -sectors 419020720 \(image)"])
    #expect(try capacity(image) == ComponentWorld.capacity)
}

/// hdiutil left the same half state behind, and growing alone did not repair it either.
@Test func aStoppedResizeOfHdiutilIsRepairedToo() throws {
    let image = LockedBox("")
    let world = try compactWorld { exe, args in
        guard exe == "/usr/bin/hdiutil", args.first == "resize", args.last == image.value else { return nil }
        if args[2] == "min" { try? writeCapacity(600_000_000, of: image.value) }
        else if (try? DiskImageTool.capacity(of: image.value)) != ComponentWorld.capacity { try? writeCapacity(ComponentWorld.capacity, of: image.value) }
        return nil
    }
    let mounts = Components.mounts(ids: ["archives"], config: world.config)
    image.update { $0 = mounts[0].imagePath }
    var journal = try MountOperation(kind: .compact, config: world.config, uuid: try #require(world.saved()).volumeUUID,
                                     previous: world.saved(), mounts: mounts, table: world.state.mounts())
    journal.sizes = ["archives": ImageSize(bytes: ComponentWorld.capacity, sectors: 419_020_720)]
    try journal.save(world.config)
    world.state.detach(mounts[0])
    try writeCapacity(ComponentWorld.capacity, volume: 452_984_832, of: image.value)
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(try volumeSize(image.value) == ComponentWorld.capacity)
    #expect(world.attached == ["archives", "previews"])
}

/// The power goes at one of these moments. No later command works, and the journal stays as it was then.
@Test(arguments: ["before the shrink", "while it shrinks", "after the shrink", "after the compact", "while it grows", "after it grew"], ["recover", "repair"])
func aStoppedCompactPutsTheSizeBack(_ moment: String, _ command: String) throws {
    let (journal, current) = (LockedBox<Data?>(nil), LockedBox<ComponentWorld?>(nil))
    let world = try compactWorld(["archives", "previews", "derived-data"]) { _, args in
        guard let world = current.value else { return nil }
        let image = args.last ?? ""
        let gone = ProcessResult(exitCode: 1, stdout: "", stderr: "the power is gone")
        if journal.value != nil { return args.contains("--help") || args.first == "info" ? nil : gone }
        guard image == world.config.mountArchivesImage else { return nil }
        let isShrink = args.starts(with: ["image", "resize", "--size", "min"])
        let isGrow = args.contains("resize") && !isShrink
        func stop(size: Int64 = ComponentWorld.capacity, volume: Int64 = 600_000_000) -> ProcessResult {
            try? writeCapacity(size, volume: volume, of: image)
            journal.update { $0 = try? Data(contentsOf: URL(fileURLWithPath: MountOperation.path(world.config))) }
            return gone
        }
        switch moment {
        case "before the shrink" where isShrink, "after it grew" where isGrow: return stop(volume: ComponentWorld.capacity)
        // A killed resize left both like this: the image has its size, and the volume does not use it.
        case "while it shrinks" where isShrink, "while it grows" where isGrow: return stop()
        case "after the shrink" where isShrink, "after the compact" where args.first == "compact": return stop(size: 600_000_000)
        default: return nil
        }
    }
    current.update { $0 = world }
    let error = #expect(throws: CommandError.self) { try world.compact(only: ["archives", "previews"]) }
    #expect(error?.message.contains("the power is gone") == true)
    try #require(journal.value).write(to: URL(fileURLWithPath: MountOperation.path(world.config)))
    #expect(world.attached == ["derived-data"])

    // Nobody attaches an image that is still small.
    current.update { $0 = nil }
    #expect(throws: CommandError.self) { try world.actions.reconcileInstalled(config: world.config) }
    #expect(world.attached == ["derived-data"])

    if command == "recover" { _ = try world.actions.recover(config: world.config, dryRun: false) }
    else { _ = try world.install() }
    for mount in Components.mounts(ids: ["archives", "previews"], config: world.config) {
        #expect(try capacity(mount.imagePath) == ComponentWorld.capacity)
        #expect(try volumeSize(mount.imagePath) == ComponentWorld.capacity)
    }
    #expect(world.attached == ["derived-data", "archives", "previews"])
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    #expect(world.saved()?.components == ["derived-data", "archives", "previews"])
}

/// An image that macOS cannot make smaller is as good as before. It must not lock everything for ever.
@Test(arguments: ["now", "recover"]) func anImageThatCannotShrinkStaysInUse(_ when: String) throws {
    let refusing = LockedBox<ComponentWorld?>(nil)
    let world = try compactWorld { _, args in
        guard let world = refusing.value, args.contains("resize"), args.last == world.config.mountArchivesImage else { return nil }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "cannot be resized")
    }
    refusing.update { $0 = world }
    if when == "now" {
        let error = #expect(throws: CommandError.self) { try world.compact() }
        #expect(error?.message.contains("cannot be resized") == true && error?.message.contains("mounts recover") == false)
    } else {
        let mounts = Components.mounts(ids: ["archives"], config: world.config)
        var journal = try MountOperation(kind: .compact, config: world.config, uuid: try #require(world.saved()).volumeUUID,
                                         previous: world.saved(), mounts: mounts, table: world.state.mounts())
        journal.sizes = ["archives": ImageSize(bytes: ComponentWorld.capacity, sectors: nil)]
        try journal.save(world.config)
        world.state.detach(mounts[0])
        let lines = try world.actions.recover(config: world.config, dryRun: false)
        // The volume can be smaller than its image, and nobody can see that from outside.
        #expect(lines.contains { $0.contains("archives") && $0.contains("cannot be resized") && $0.contains("mounts compact --detach --only archives") })
    }
    #expect(world.attached == ["archives", "previews"])
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
}

/// A small image that cannot grow is too small to use. It stays away, and the others come back.
@Test func anImageThatCannotGrowStaysLocked() throws {
    let refusing = LockedBox(false)
    let world = try compactWorld { _, args in
        refusing.value && args.contains("\(ComponentWorld.capacity)") && args.last?.contains("Archives") == true
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "the SSD is full") : nil
    }
    refusing.update { $0 = true }
    let error = #expect(throws: CommandError.self) { try world.compact() }
    #expect(error?.message.contains("the SSD is full") == true && error?.message.contains("macos-offload mounts recover") == true)
    #expect(world.attached == ["previews"])
    #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    refusing.update { $0 = false }
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(world.attached == ["archives", "previews"])
    #expect(try capacity(world.config.mountArchivesImage) == ComponentWorld.capacity)
}

@Test func aDryRunRepairOnlySaysThatACompactStopped() throws {
    let world = try compactWorld { _, args in
        args.contains("\(ComponentWorld.capacity)") ? ProcessResult(exitCode: 1, stdout: "", stderr: "no") : nil
    }
    #expect(throws: CommandError.self) { try world.compact(only: ["archives"]) }
    let before = world.runner.commands.filter { $0.contains(" resize ") || $0.contains(" attach ") }
    let plan = try world.install(dryRun: true)
    #expect(plan.contains { $0.contains("interrupted compact") })
    #expect(world.runner.commands.filter { $0.contains(" resize ") || $0.contains(" attach ") } == before)
    #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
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
    // An empty image can still need 436 MB, and holes in that part stay. So 60 MB can give back nothing.
    #expect(FileManager.default.createFile(atPath: big, contents: nil))
    let file = try #require(FileHandle(forWritingAtPath: big))
    let part = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    for _ in 0..<600 { try file.write(contentsOf: part) }
    try file.close()
    try SystemVolumeSyncer().sync(mountPoint: mount.mountPoint)
    try FileManager.default.removeItem(atPath: big)
    let (size, used) = (try capacity(mount.imagePath), DiskUsage.bytes(mount.imagePath))
    let volume = try mountedSize(mount.mountPoint)
    let result = try actions.compact(config: c, only: nil, dryRun: false, detach: true)
    // hdiutil compact alone gives almost nothing back.
    #expect(used - DiskUsage.bytes(mount.imagePath) > 400_000_000)
    #expect(try capacity(mount.imagePath) == size)
    #expect(try mountedSize(mount.mountPoint) == volume)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "kept")
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    print("compact:", result)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"), arguments: ["recover", "repair"], [false, true])
func aRealImageThatStayedSmallGetsItsSizeBack(_ command: String, isKilledResize: Bool) throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: c).first)
    defer { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    func install() throws -> [String] {
        try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: [mount.id]))
    }
    _ = try install()
    let marker = mount.mountPoint + "/marker"
    try "kept".write(toFile: marker, atomically: true, encoding: .utf8)
    let (bytes, volume) = (try capacity(mount.imagePath), try mountedSize(mount.mountPoint))
    let saved = try #require(try MountLifecycleFiles.loadConfiguration(config: c, fileManager: .default))
    let table = try actions.state.mounts()
    _ = try actions.unmount(managedMount: mount, dryRun: false, unlock: false)
    // What a compact did when the power went.
    var journal = try MountOperation(kind: .compact, config: c, uuid: saved.volumeUUID, previous: saved, mounts: [mount], table: table)
    let size = try actions.images.size(imagePath: mount.imagePath)
    journal.sizes = [mount.id: size]
    try journal.save(c)
    let shrink = DiskImageTool.shrinkCommand(imagePath: mount.imagePath, from: size)
    #expect(try SystemCommandRunner().run(shrink[0], arguments: Array(shrink.dropFirst()), environment: [:]).succeeded)
    #expect(try capacity(mount.imagePath) < bytes)
    if isKilledResize {
        // The state that a killed resize left in the lab.
        let list = mount.imagePath + "/Info.plist"
        var info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: list)), format: nil) as? [String: Any])
        info["size"] = bytes
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: list))
    }
    #expect(throws: CommandError.self) { try actions.reconcileInstalled(config: c) }

    _ = try command == "recover" ? actions.recover(config: c, dryRun: false) : install()
    #expect(try capacity(mount.imagePath) >= bytes)
    #expect(try mountedSize(mount.mountPoint) == volume)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "kept")
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    print("resized with", shrink)
}

/// A journal as a compact leaves it when the power goes, and the image detached.
private func stopCompact(_ world: ComponentWorld, small: Int64? = nil) throws -> ManagedMount {
    let mount = Components.mounts(ids: ["archives"], config: world.config)[0]
    var journal = try MountOperation(kind: .compact, config: world.config, uuid: try #require(world.saved()).volumeUUID,
                                     previous: world.saved(), mounts: [mount], table: world.state.mounts())
    journal.sizes = ["archives": ImageSize(bytes: ComponentWorld.capacity, sectors: nil)]
    try journal.save(world.config)
    world.state.detach(mount)
    if let small { try writeCapacity(small, of: mount.imagePath) }
    return mount
}

/// Somebody put another image there, for example from a backup. The journal says nothing about that one.
@Test func aReplacedImageKeepsItsOwnSize() throws {
    let world = try compactWorld()
    let mount = try stopCompact(world)
    let copy = mount.imagePath + ".copy"
    try FileManager.default.copyItem(atPath: mount.imagePath, toPath: copy)
    try FileManager.default.moveItem(atPath: mount.imagePath, toPath: mount.imagePath + ".old")
    try FileManager.default.moveItem(atPath: copy, toPath: mount.imagePath)
    let lines = try world.actions.recover(config: world.config, dryRun: false)
    #expect(!world.runner.commands.contains { $0.contains(" resize ") })
    #expect(lines.contains { $0.contains("archives") && $0.contains("replaced") })
    #expect(world.attached == ["archives", "previews"])
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
}

/// The image is replaced between the two resizes. The new one is not made as large as the old one.
@Test(arguments: ["compact", "recover"]) func anImageThatIsReplacedDuringTheWorkIsNotResized(_ command: String) throws {
    let place = LockedBox("")
    let world = try compactWorld { _, args in
        guard !place.value.isEmpty, args.starts(with: ["image", "resize", "--size", "min"]) else { return nil }
        let image = place.value
        place.update { $0 = "" }
        try? FileManager.default.copyItem(atPath: image, toPath: image + ".copy")
        try? FileManager.default.moveItem(atPath: image, toPath: image + ".old")
        try? FileManager.default.moveItem(atPath: image + ".copy", toPath: image)
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
    let mount = Components.mounts(ids: ["archives"], config: world.config)[0]
    if command == "recover" { _ = try stopCompact(world) }
    place.update { $0 = mount.imagePath }
    let before = world.runner.commands.count
    #expect(throws: CommandError.self) {
        _ = try command == "recover" ? world.actions.recover(config: world.config, dryRun: false) : world.compact(only: ["archives"])
    }
    #expect(!world.runner.commands.contains { $0.contains(" resize ") && $0.contains("\(ComponentWorld.capacity)") })
    #expect(!world.runner.commands.dropFirst(before).contains { $0.contains(" compact ") })
}

/// Mounted before the journal says so, a later recover would find it in use and refuse it for ever.
@Test func anImageIsNotMountedWhenTheJournalCannotBeWritten() throws {
    let folder = LockedBox("")
    let world = try compactWorld { _, args in
        // From the last resize on, nothing can be written next to the journal.
        if !folder.value.isEmpty, args.contains("\(ComponentWorld.capacity)"), args.contains("resize") { chmod(folder.value, 0o500) }
        return nil
    }
    let mount = try stopCompact(world, small: 600_000_000)
    let support = world.config.applicationSupportDirectory
    folder.update { $0 = support }
    defer { chmod(support, 0o700) }
    #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
    #expect(world.attached == ["previews"])

    folder.update { $0 = "" }
    chmod(support, 0o700)
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(world.attached == ["archives", "previews"])
    #expect(try capacity(mount.imagePath) == ComponentWorld.capacity)
}

/// A resize moves data. An image that is perhaps damaged is left alone until a check says that it is good.
@Test(arguments: [false, true]) func anImageThatWasNotCheckedAfterALossIsNotCompacted(isMounted: Bool) throws {
    let answer = LockedBox<Int32>(124)
    let world = try compactWorld { exe, _ in
        exe == "/sbin/fsck_apfs" ? ProcessResult(exitCode: answer.value, stdout: "", stderr: "") : nil
    }
    let mount = Components.mounts(ids: ["archives"], config: world.config)[0]
    world.actions.markForCheck([mount], config: world.config)
    if !isMounted { world.state.detach(mount) }
    let error = #expect(throws: CommandError.self) { try world.compact(only: ["archives"]) }
    #expect(error?.message.contains("archives was not checked for damage") == true)
    #expect(!world.runner.commands.contains { $0.contains(" resize ") || $0.contains(" compact ") })
    #expect(world.attached == (isMounted ? ["archives", "previews"] : ["previews"]))

    answer.update { $0 = 0 }
    _ = try world.compact(only: ["archives"])
    #expect(world.runner.commands.contains { $0.contains(" compact ") })
}

@Test func theOthersAreSavedWhileARecoveryResizes() throws {
    let syncer = RecordingSyncer()
    let place = LockedBox("")
    let world = try compactWorld { _, args in
        guard !place.value.isEmpty, args.contains("resize") else { return nil }
        let end = ContinuousClock.now + .seconds(5)
        while !syncer.synced.contains(place.value), .now < end { usleep(5_000) }
        return nil
    }
    _ = try stopCompact(world)
    let previews = Components.mounts(ids: ["previews"], config: world.config)[0].mountPoint
    place.update { $0 = previews }
    var actions = world.actions
    actions.syncer = syncer
    actions.saveInterval = 0.01
    _ = try actions.recover(config: world.config, dryRun: false)
    #expect(syncer.synced.contains(previews))
}

// MARK: - who still has the image open

private let helper = "/System/Library/PrivateFrameworks/DiskImages.framework/Resources/diskimages-helper"

/// hdiutil that died leaves its helper, and that one keeps the image. Nothing can resize it then.
@Test(arguments: ["recover", "repair"], [ComponentWorld.capacity, 600_000_000])
func aHelperThatKeepsTheImageIsNamedAndTheJournalStays(_ command: String, _ size: Int64) throws {
    let held = LockedBox("")
    let world = try compactWorld { exe, args in
        guard !held.value.isEmpty else { return nil }
        if exe == "/usr/sbin/lsof" {
            let isAsked = args.contains(held.value + "/token")
            return ProcessResult(exitCode: 0, stdout: isAsked ? "p222\nu501\nf5\nG0x3;0x0\nn\(held.value)/token\n" : "", stderr: "")
        }
        if exe == "/bin/ps" { return ProcessResult(exitCode: 0, stdout: "\(getuid()) 222 \(helper)\n", stderr: "") }
        guard args.contains("resize"), args.last == held.value else { return nil }
        return ProcessResult(exitCode: 35, stdout: "", stderr: "Resource temporarily unavailable")
    }
    let mount = Components.mounts(ids: ["archives"], config: world.config)[0]
    var journal = try MountOperation(kind: .compact, config: world.config, uuid: try #require(world.saved()).volumeUUID,
                                     previous: world.saved(), mounts: [mount], table: world.state.mounts())
    journal.sizes = ["archives": ImageSize(bytes: ComponentWorld.capacity, sectors: nil)]
    try journal.save(world.config)
    world.state.detach(mount)
    try writeCapacity(size, volume: 600_000_000, of: mount.imagePath)
    held.update { $0 = mount.imagePath }
    func goOn() throws {
        _ = try command == "recover" ? world.actions.recover(config: world.config, dryRun: false) : world.install()
    }

    let error = #expect(throws: CommandError.self) { try goOn() }
    #expect(error?.message.contains("diskimages-helper (PID 222)") == true)
    #expect(error?.message.contains(mount.imagePath) == true && error?.message.contains("kill -9 222") == true)
    #expect(error?.message.contains("macos-offload mounts recover") == true)
    #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    #expect(world.attached == ["previews"])
    #expect(!world.runner.commands.contains { $0.contains("kill") })

    held.update { $0 = "" }
    try goOn()
    #expect(try volumeSize(mount.imagePath) == ComponentWorld.capacity)
    #expect(world.attached == ["archives", "previews"])
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
}

/// A backup that reads the image is only in the way when macOS then refuses the resize.
@Test(arguments: [false, true]) func aProgramThatOnlyReadsTheImageIsNamedWhenTheResizeFails(fails: Bool) throws {
    let refuses = LockedBox(false)
    let world = try compactWorld { exe, args in
        if exe == "/usr/sbin/lsof", args.contains(where: { $0.hasSuffix("/token") }) {
            return ProcessResult(exitCode: 0, stdout: "p333\nu501\nf5\nG0x1;0x0\nn/x\n", stderr: "")
        }
        if exe == "/bin/ps" { return ProcessResult(exitCode: 0, stdout: "\(getuid()) 333 /usr/local/bin/backup\n", stderr: "") }
        guard refuses.value, args.contains("resize") else { return nil }
        return ProcessResult(exitCode: 35, stdout: "", stderr: "Resource temporarily unavailable")
    }
    let mount = Components.mounts(ids: ["archives"], config: world.config)[0]
    var journal = try MountOperation(kind: .compact, config: world.config, uuid: try #require(world.saved()).volumeUUID,
                                     previous: world.saved(), mounts: [mount], table: world.state.mounts())
    journal.sizes = ["archives": ImageSize(bytes: ComponentWorld.capacity, sectors: nil)]
    try journal.save(world.config)
    world.state.detach(mount)
    refuses.update { $0 = fails }
    if fails {
        let error = #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
        #expect(error?.message.contains("backup (PID 333)") == true && error?.message.contains("kill") == false)
        #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    } else {
        _ = try world.actions.recover(config: world.config, dryRun: false)
        #expect(world.attached == ["archives", "previews"])
    }
}

/// Ctrl-C while hdiutil works. The images get their size back and are mounted before we go.
@Test func aStopInTheMiddleOfACompactPutsEverythingBack() throws {
    let stopped = LockedBox(false)
    let cutOff = LockedBox<[Bool]>([])
    let world = try compactWorld { _, args in
        // The runner ends a command whose window is not valid any more.
        guard args.first == "compact" else { return nil }
        stopped.update { $0 = true }
        let isEnded = PowerWindow.current?.valid() == false
        cutOff.update { $0.append(isEnded) }
        return isEnded ? ProcessResult(exitCode: 124, stdout: "", stderr: "canceled") : nil
    }
    let said = LockedBox<[String]>([])
    var actions = world.actions
    actions.isStopped = { stopped.value }
    actions.onStep = { line in said.update { $0.append(line) } }
    let error = #expect(throws: CommandError.self) { try actions.compact(config: world.config, only: nil, dryRun: false, detach: true) }
    #expect(cutOff.value == [true])
    #expect(error?.message.contains("Stopped") == true)
    #expect(said.value.contains { $0.contains("Stopped") })
    #expect(world.attached == ["archives", "previews"])
    #expect(try volumeSize(world.config.mountArchivesImage) == ComponentWorld.capacity)
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
}

/// A real compact is over in a moment, and ps is too slow to see it.
private func isCompacting(below parent: pid_t) -> Bool {
    var children = [pid_t](repeating: 0, count: 32)
    let count = Int(proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.size)))
    return children.prefix(max(0, count)).contains { child in
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, child]
        var size = 65_536
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &data, &size, nil, 0) == 0 else { return false }
        let words = data.prefix(size).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return words.contains("compact") && words.contains { $0.hasSuffix("hdiutil") }
    }
}

/// Stops the built tool while hdiutil compacts a real image. Temporary root and home only.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"), arguments: [(SIGTERM, ""), (SIGINT, ""), (SIGHUP, ""), (SIGKILL, "recover"), (SIGKILL, "repair")])
func aRealCompactThatIsStoppedCanBeFinished(_ signal: Int32, _ command: String) throws {
    let tool = try #require(builtTool(), "macos-offload is not built next to the tests")
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: c).first)
    defer {
        if (try? actions.unmount(managedMount: mount, dryRun: false)) != nil { try? FileManager.default.removeItem(atPath: c.root) }
    }
    func install() throws -> [String] {
        try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: [mount.id]))
    }
    _ = try install()
    let marker = mount.mountPoint + "/marker"
    try "kept".write(toFile: marker, atomically: true, encoding: .utf8)
    let part = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    #expect(FileManager.default.createFile(atPath: mount.mountPoint + "/big", contents: nil))
    let file = try #require(FileHandle(forWritingAtPath: mount.mountPoint + "/big"))
    for _ in 0..<300 { try file.write(contentsOf: part) }
    try file.close()
    try SystemVolumeSyncer().sync(mountPoint: mount.mountPoint)
    try FileManager.default.removeItem(atPath: mount.mountPoint + "/big")
    let (bytes, volume) = (try capacity(mount.imagePath), try mountedSize(mount.mountPoint))

    let child = Process()
    child.executableURL = URL(fileURLWithPath: tool)
    child.arguments = ["mounts", "compact", "--detach", "--root", c.root, "--home", c.home]
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    let end = Date() + 60
    while child.isRunning, Date() < end, !isCompacting(below: child.processIdentifier) { usleep(1_000) }
    try #require(child.isRunning, "it was too fast")
    kill(child.processIdentifier, signal)
    child.waitUntilExit()

    if signal == SIGKILL {
        // Nobody can hold this one back. Whoever goes on is told who has the image, and what to do.
        for _ in 0..<5 {
            do { _ = try command == "recover" ? actions.recover(config: c, dryRun: false) : install(); break } catch {
                let text = actions.describe(error)
                print("recover:", command, text)
                let step = try #require(text.firstMatch(of: /kill -9 (\d+)/))
                // Only the helper of this test: it has this image open.
                kill(try #require(pid_t(step.1)), SIGKILL)
                usleep(300_000)
            }
        }
    } else {
        #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == signal)
    }
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(c)))
    #expect(try capacity(mount.imagePath) >= bytes)
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    #expect(try mountedSize(mount.mountPoint) == volume)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "kept")
}
