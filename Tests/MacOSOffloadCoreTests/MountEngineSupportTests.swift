import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

// MARK: - free-space reserve

private let megabyte: Int64 = 1024 * 1024

@Test func reserveTakesRealBlocksNotASparseFile() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let reserve = SpaceReserve(freeBytes: { _ in 100 * megabyte })

    let actions = try reserve.ensure(config: config, bytes: 8 * megabyte, dryRun: false)

    var info = stat()
    #expect(stat(config.spaceReservePath, &info) == 0)
    #expect(Int64(info.st_size) == 8 * megabyte)
    #expect(Int64(info.st_blocks) * 512 >= 8 * megabyte)
    #expect(actions.count == 1 && actions[0].hasPrefix("reserve 8 MB at "))
}

@Test func reserveIsSkippedWithANoteWhenTheVolumeHasNoRoomForIt() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let reserve = SpaceReserve(freeBytes: { _ in 16 * megabyte - 1 })

    let actions = try reserve.ensure(config: config, bytes: 8 * megabyte, dryRun: false)

    #expect(!FileManager.default.fileExists(atPath: config.spaceReservePath))
    #expect(actions.count == 1 && actions[0].hasPrefix("skipped the free-space reserve"))
}

@Test func reserveDryRunAndExistingReserveWriteNothing() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let reserve = SpaceReserve(freeBytes: { _ in 100 * megabyte })

    #expect(try reserve.ensure(config: config, bytes: 8 * megabyte, dryRun: true).count == 1)
    #expect(!FileManager.default.fileExists(atPath: config.spaceReservePath))

    _ = try reserve.ensure(config: config, bytes: 8 * megabyte, dryRun: false)
    #expect(try reserve.ensure(config: config, bytes: 4 * megabyte, dryRun: false).isEmpty)
    var info = stat()
    #expect(stat(config.spaceReservePath, &info) == 0)
    #expect(Int64(info.st_size) == 8 * megabyte)
}

@Test func releaseRemovesOnlyTheReserveFile() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let reserve = SpaceReserve(freeBytes: { _ in 100 * megabyte })
    _ = try reserve.ensure(config: config, bytes: 8 * megabyte, dryRun: false)
    let neighbour = "\(config.xcodeRoot)/keep.txt"
    try "keep".write(toFile: neighbour, atomically: true, encoding: .utf8)

    #expect(try reserve.release(config: config, dryRun: true).first?.hasPrefix("release the free-space reserve") == true)
    #expect(FileManager.default.fileExists(atPath: config.spaceReservePath))

    _ = try reserve.release(config: config, dryRun: false)
    #expect(!FileManager.default.fileExists(atPath: config.spaceReservePath))
    #expect(FileManager.default.fileExists(atPath: neighbour))
    #expect(try reserve.release(config: config, dryRun: false).first?.hasPrefix("no free-space reserve") == true)
}

@Test func reserveCheckFailsWarnsAndPassesByFreeSpace() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let gigabyte = 1024 * megabyte

    let full = SpaceReserve(freeBytes: { _ in 200 * megabyte }).check(config: config)
    #expect(full.status == .fail)
    #expect(full.detail?.contains("there is no reserve file to release") == true)

    _ = try SpaceReserve(freeBytes: { _ in 100 * megabyte }).ensure(config: config, bytes: 8 * megabyte, dryRun: false)
    let fullWithReserve = SpaceReserve(freeBytes: { _ in 200 * megabyte }).check(config: config)
    #expect(fullWithReserve.status == .fail)
    #expect(fullWithReserve.detail?.contains("macos-offload mounts reserve --release") == true)

    #expect(SpaceReserve(freeBytes: { _ in 3 * gigabyte }).check(config: config).status == .warn)
    #expect(SpaceReserve(freeBytes: { _ in 50 * gigabyte }).check(config: config).status == .pass)

    let unreadable = SpaceReserve(freeBytes: { _ in throw CommandError("no statfs", exitCode: 74) }).check(config: config)
    #expect(unreadable.status == .fail)
    #expect(unreadable.detail == "no statfs")

    let absent = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)", home: config.home)
    #expect(SpaceReserve(freeBytes: { _ in 0 }).check(config: absent).status == .warn)
}

@Test func reserveSizeOptionIsValidated() throws {
    #expect(try SpaceReserve.bytes(fromMegabytes: nil) == SpaceReserve.defaultBytes)
    #expect(try SpaceReserve.bytes(fromMegabytes: "64") == 64 * megabyte)
    for bad in ["0", "15", "-4", "abc", "1.5", "", "99999999"] {
        #expect(throws: CommandError.self) { _ = try SpaceReserve.bytes(fromMegabytes: bad) }
    }
}

// MARK: - periodic flush

final class RecordingSyncer: VolumeSyncing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private let failing: Set<String>

    init(failing: Set<String> = []) {
        self.failing = failing
    }

    var synced: [String] { lock.withLock { recorded } }

    func sync(mountPoint: String) throws {
        lock.withLock { recorded.append(mountPoint) }
        if failing.contains(mountPoint) {
            throw CommandError("cannot flush \(mountPoint): Input/output error", exitCode: 74)
        }
    }
}

@Test func flushTouchesOnlyLiveManagedMountsThenTheExternalVolume() throws {
    let (config, _) = try engineFixture()
    // DerivedData: mounted from its image, image present -> flushed.
    // Devices: mounted, but its image file is gone (pulled disk) -> never touched.
    // Archives: bare folder, nothing mounted -> never touched.
    try FileManager.default.removeItem(atPath: config.deviceStoreImage)
    let state = FakeMountState(
        mounts: [
            MountEntry(device: "/dev/disk20s1", mountPoint: config.mountDerivedDataMount, fileSystem: "apfs", ownersIgnored: false),
            MountEntry(device: "/dev/disk21s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)
        ],
        attachments: [
            DiskImageAttachment(imagePath: config.mountDerivedDataImage, devices: ["/dev/disk20", "/dev/disk20s1"], mountPoints: [config.mountDerivedDataMount]),
            DiskImageAttachment(imagePath: config.deviceStoreImage, devices: ["/dev/disk21", "/dev/disk21s1"], mountPoints: [config.deviceMount])
        ]
    )
    let syncer = RecordingSyncer()

    let outcomes = try MountFlusher(state: state, syncer: syncer).flush(config: config)

    #expect(syncer.synced == [config.mountDerivedDataMount, config.root])
    #expect(outcomes.allSatisfy { $0.error == nil })
}

@Test func flushDoesNothingWhenNothingIsMounted() throws {
    let (config, _) = try engineFixture()
    let syncer = RecordingSyncer()

    let outcomes = try MountFlusher(state: FakeMountState(), syncer: syncer).flush(config: config)

    #expect(outcomes.isEmpty)
    #expect(syncer.synced.isEmpty)
}

@Test func flushSkipsAFolderMountedFromSomeoneElsesImage() throws {
    let (config, _) = try engineFixture()
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk20s1", mountPoint: config.mountDerivedDataMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: "/Users/Shared/Other.sparsebundle", devices: ["/dev/disk20"], mountPoints: [config.mountDerivedDataMount])]
    )
    let syncer = RecordingSyncer()

    #expect(try MountFlusher(state: state, syncer: syncer).flush(config: config).isEmpty)
    #expect(syncer.synced.isEmpty)
}

@Test func oneFailedFlushIsReportedAndDoesNotStopTheOthers() throws {
    let (config, _) = try engineFixture()
    let state = FakeMountState(
        mounts: ManagedMounts.classic(config: config).map {
            MountEntry(device: "/dev/disk9s1", mountPoint: $0.mountPoint, fileSystem: "apfs", ownersIgnored: false)
        },
        attachments: ManagedMounts.classic(config: config).map {
            DiskImageAttachment(imagePath: $0.imagePath, devices: ["/dev/disk9"], mountPoints: [$0.mountPoint])
        }
    )
    let syncer = RecordingSyncer(failing: [config.mountDerivedDataMount])

    let outcomes = try MountFlusher(state: state, syncer: syncer).flush(config: config)

    #expect(outcomes.count == 4)
    #expect(outcomes.filter { $0.error != nil }.map(\.path) == [config.mountDerivedDataMount])
    #expect(syncer.synced.last == config.root)
}

@Test func flushReportsAnUnreadableMountTableInsteadOfPretendingSuccess() throws {
    let (config, _) = try engineFixture()
    struct Broken: MountStateReading {
        func mounts() throws -> [MountEntry] { throw MountStateError.mountTable("boom") }
        func attachments() throws -> [DiskImageAttachment] { [] }
    }

    #expect(throws: (any Error).self) {
        _ = try MountFlusher(state: Broken(), syncer: RecordingSyncer()).flush(config: config)
    }
}

@Test func realVolumeSyncSucceedsOnATemporaryFolderAndFailsOnAMissingOne() throws {
    let folder = try engineTemporaryDirectory()
    try SystemVolumeSyncer().sync(mountPoint: folder)
    #expect(throws: CommandError.self) {
        try SystemVolumeSyncer().sync(mountPoint: "\(folder)/missing")
    }
}

@Test func flushIntervalComesFromTheEnvironmentWithASafeDefault() {
    #expect(MountAgent.flushInterval(from: [:]) == MountAgent.defaultFlushInterval)
    // What a pull can lose depends on both.
    #expect(MountAgent.defaultFlushInterval == 1)
    #expect(MountAgent.flushLeeway == .milliseconds(100))
    #expect(MountAgent.flushInterval(from: ["MACOS_OFFLOAD_FLUSH_SECONDS": "0"]) == 0)
    #expect(MountAgent.flushInterval(from: ["MACOS_OFFLOAD_FLUSH_SECONDS": "12"]) == 12)
    #expect(MountAgent.flushInterval(from: ["MACOS_OFFLOAD_FLUSH_SECONDS": "-3"]) == MountAgent.defaultFlushInterval)
    #expect(MountAgent.flushInterval(from: ["MACOS_OFFLOAD_FLUSH_SECONDS": "soon"]) == MountAgent.defaultFlushInterval)
}

// MARK: - parsers and the real state reader

@Test func mountTableLinesAreParsedIncludingSpacesAndIgnoredOwnership() {
    let output = """
    /dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)
    /dev/disk9s1 on /Users/me/Library/Developer/Xcode/DerivedData (apfs, local, nodev, nosuid, journaled, nobrowse, mounted by me)
    /dev/disk7s2 on /Volumes/My Disk (old) (apfs, local, nodev, nosuid, journaled, noowners)
    map auto_home on /System/Volumes/Data/home (autofs, automounted, nobrowse)
    garbage line
    """

    let entries = TextParsers.mountEntries(in: output)

    #expect(entries.count == 4)
    #expect(entries[1] == MountEntry(device: "/dev/disk9s1", mountPoint: "/Users/me/Library/Developer/Xcode/DerivedData", fileSystem: "apfs", ownersIgnored: false))
    #expect(entries[2].mountPoint == "/Volumes/My Disk (old)")
    #expect(entries[2].ownersIgnored)
    #expect(entries.entry(at: "/Volumes/My Disk (old)") != nil)
    #expect(entries.entry(at: "/Volumes/My Disk") == nil)
}

@Test func attachedImagesAreParsedWithTheirDevicesAndMountPoints() {
    let output = """
    framework       : 671.100.2
    driver          : 671.100.2
    ================================================
    image-path      : /Volumes/SSD/Xcode/XcodeDefaults/DerivedData.sparsebundle
    image-alias     : /Volumes/SSD/Xcode/XcodeDefaults/DerivedData.sparsebundle
    writeable       : TRUE
    /dev/disk10\t\t
    /dev/disk11\tEF57347C-0000-11AA-AA11-00306543ECAC\t
    /dev/disk11s1\t41504653-0000-11AA-AA11-00306543ECAC\t/Users/me/Library/Developer/Xcode/DerivedData
    ================================================
    image-path      : /Volumes/SSD/Xcode/XcodeDefaults/Archives.sparsebundle
    /dev/disk12\t\t
    """

    let attachments = TextParsers.hdiutilAttachments(in: output)

    #expect(attachments.count == 2)
    #expect(attachments[0].imagePath == "/Volumes/SSD/Xcode/XcodeDefaults/DerivedData.sparsebundle")
    #expect(attachments[0].devices == ["/dev/disk10", "/dev/disk11", "/dev/disk11s1"])
    #expect(attachments[0].mountPoints == ["/Users/me/Library/Developer/Xcode/DerivedData"])
    #expect(attachments[0].wholeDisk == "/dev/disk10")
    #expect(attachments[1].mountPoints.isEmpty)
    #expect(attachments[1].wholeDisk == "/dev/disk12")
    #expect(attachments.contains(imagePath: "/Volumes/SSD/Xcode/XcodeDefaults/DerivedData.sparsebundle", mountedAt: "/Users/me/Library/Developer/Xcode/DerivedData"))
    #expect(!attachments.contains(imagePath: "/Volumes/SSD/Xcode/XcodeDefaults/Archives.sparsebundle", mountedAt: "/Users/me/Library/Developer/Xcode/Archives"))
}

@Test func pathsMatchAcrossThePrivatePrefix() {
    #expect(PathMatching.same("/tmp/a/b", "/private/tmp/a/b"))
    #expect(PathMatching.same("/private/var/folders/x", "/var/folders/x"))
    #expect(!PathMatching.same("/tmp/a/b", "/tmp/a/bc"))
    #expect(PathMatching.isDescendant("/private/tmp/a/b/c", of: "/tmp/a/b"))
    #expect(!PathMatching.isDescendant("/tmp/a/bc", of: "/tmp/a/b"))
    #expect(!PathMatching.isDescendant("/tmp/a/b", of: "/tmp/a/b"))
}

@Test func theRealStateReaderSeesTheBootVolumeAndListsImagesWithoutError() throws {
    let state = SystemMountState()

    let mounts = try state.mounts()
    #expect(mounts.contains { $0.mountPoint == "/" })
    #expect(mounts.allSatisfy { $0.mountPoint.hasPrefix("/") && !$0.fileSystem.isEmpty })

    for attachment in try state.attachments() {
        #expect(attachment.imagePath.hasPrefix("/"))
    }
}

// MARK: - creating an image

@Test func theDeviceOfANewImageIsTheFirstWholeDiskInTheAttachOutput() {
    #expect(DiskImageTool.firstDevice(in: "/dev/disk14          \tGUID_partition_scheme\n/dev/disk14s1\tApple_APFS\n") == "/dev/disk14")
    #expect(DiskImageTool.firstDevice(in: "warning: something\n/dev/disk7\n") == "/dev/disk7")
    #expect(DiskImageTool.firstDevice(in: "/dev/disk14s1\tApple_APFS\n") == nil)
    #expect(DiskImageTool.firstDevice(in: "") == nil)
}

@Test func aFailedFormatReleasesTheDeviceAndRemovesTheHalfMadeImage() throws {
    let image = try engineTemporaryDirectory() + "/New.sparsebundle"
    let released = LockedBox(false)
    let runner = EngineRunner { executable, arguments in
        if executable == "/usr/sbin/diskutil", arguments.starts(with: ["image", "create", "blank", "--format"]) {
            try? FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: true)
        }
        if executable == "/usr/sbin/diskutil", arguments.prefix(2) == ["image", "attach"] {
            return ProcessResult(exitCode: 0, stdout: "/dev/disk44\n", stderr: "")
        }
        if executable == "/usr/bin/hdiutil", !released.value {
            return ProcessResult(exitCode: 0, stdout: "image-path      : \(image)\n/dev/disk44\tGUID_partition_scheme\t\n", stderr: "")
        }
        if arguments == ["eject", "/dev/disk44"] { released.update { $0 = true } }
        if executable == "/sbin/newfs_apfs" {
            return ProcessResult(exitCode: 1, stdout: "", stderr: "newfs_apfs: device is busy")
        }
        return nil
    }

    let error = #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).create(imagePath: image, size: "1g", volumeName: "Test")
    }

    #expect(error?.message == "newfs_apfs: device is busy")
    #expect(released.value)
    #expect(!FileManager.default.fileExists(atPath: image))
}

@Test func anImageThatAttachesWithoutAVerifiableDeviceIsRetained() throws {
    let image = try engineTemporaryDirectory() + "/New.sparsebundle"
    let runner = EngineRunner { executable, arguments in
        if executable == "/usr/sbin/diskutil", arguments.starts(with: ["image", "create", "blank", "--format"]) {
            try? FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: true)
        }
        return nil
    }

    #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).create(imagePath: image, size: "1g", volumeName: "Test")
    }
    #expect(FileManager.default.fileExists(atPath: image))
    #expect(!runner.commands.contains { $0.contains("newfs_apfs") })
}

// MARK: - finding the volume by UUID

@Test func theVolumeIsFoundByUUIDWhenItIsMountedUnderAnotherName() throws {
    let home = try engineTemporaryDirectory()
    let savedRoot = "/Volumes/macos-offload-test-gone-\(UUID().uuidString)/offload"
    let config = StorageConfig(root: savedRoot, home: home)
    let volume = try engineTemporaryDirectory()
    let relocated = StorageConfig(root: "\(volume)/offload", home: home)
    for mount in ManagedMounts.classic(config: relocated) {
        try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true)
    }
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: savedRoot, volumeUUID: "AAAA-1111", volumeRelativePath: "offload"),
        config: config,
        fileManager: .default
    )
    let runner = EngineRunner { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "info" else {
            return nil
        }
        // By UUID: where the volume is mounted. By device: the volume that holds the folder.
        return arguments == ["info", "AAAA-1111"]
            ? ProcessResult(exitCode: 0, stdout: "   Volume UUID:               aaaa-1111\n   Mount Point:               \(volume)\n", stderr: "")
            : ProcessResult(exitCode: 0, stdout: "   Volume UUID:               AAAA-1111\n", stderr: "")
    }
    let actions = MountActions(runner: runner, state: FakeMountState())

    #expect(actions.effectiveConfig(config).root == relocated.root)
    #expect(throws: CommandError.self) {   // nothing really mounts with a fake runner
        _ = try actions.reconcile(config: config, dryRun: false)
    }
    try engineUnlock(config)

    #expect(runner.commands.contains { $0.contains("image attach") && $0.contains(relocated.deviceStoreImage) })
    #expect(!runner.commands.contains { $0.contains(savedRoot) && $0.contains("image attach") })
    // The saved root stays what the user configured.
    #expect(try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default)?.rootPath == savedRoot)
}

@Test func aVolumeThatAnswersWithAnotherUUIDIsNeverUsed() throws {
    let home = try engineTemporaryDirectory()
    let savedRoot = "/Volumes/macos-offload-test-gone-\(UUID().uuidString)/offload"
    let config = StorageConfig(root: savedRoot, home: home)
    let volume = try engineTemporaryDirectory()
    try FileManager.default.createDirectory(atPath: "\(volume)/offload", withIntermediateDirectories: true)
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: savedRoot, volumeUUID: "AAAA-1111", volumeRelativePath: "offload"),
        config: config,
        fileManager: .default
    )
    let runner = EngineRunner { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "info" else {
            return nil
        }
        return ProcessResult(exitCode: 0, stdout: "   Volume UUID:               BBBB-2222\n   Mount Point:               \(volume)\n", stderr: "")
    }
    let actions = MountActions(runner: runner, state: FakeMountState())

    let error = #expect(throws: CommandError.self) {
        _ = try actions.reconcile(config: config, dryRun: false)
    }

    #expect(error?.exitCode == 69)
    #expect(actions.effectiveConfig(config).root == savedRoot)
    #expect(!runner.commands.contains { $0.contains("image attach") })
}

@Test func aDifferentRootThanTheSavedOneIsRefusedEvenWhenTheVolumeIsFound() throws {
    let home = try engineTemporaryDirectory()
    let volume = try engineTemporaryDirectory()
    let savedRoot = "\(volume)/offload"
    try FileManager.default.createDirectory(atPath: savedRoot, withIntermediateDirectories: true)
    let other = try engineTemporaryDirectory()
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: savedRoot, volumeUUID: "AAAA-1111", volumeRelativePath: "offload"),
        config: StorageConfig(root: savedRoot, home: home),
        fileManager: .default
    )
    let runner = EngineRunner { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments == ["info", "AAAA-1111"] else {
            return nil
        }
        return ProcessResult(exitCode: 0, stdout: "   Volume UUID:               AAAA-1111\n   Mount Point:               \(volume)\n", stderr: "")
    }

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: FakeMountState()).reconcile(config: StorageConfig(root: other, home: home), dryRun: false)
    }

    #expect(error?.exitCode == 78)
    #expect(error?.message.contains("root mismatch") == true)
}

@Test func oldRootsBelowVolumesGetTheirRelativePathFromThePath() {
    #expect(MountActions.relativePath(belowVolumes: "/Volumes/SSD") == "")
    #expect(MountActions.relativePath(belowVolumes: "/Volumes/SSD/a/b") == "a/b")
    #expect(MountActions.relativePath(belowVolumes: "/Volumes/My Disk/offload/") == "offload")
    #expect(MountActions.relativePath(belowVolumes: "/Users/me/offload") == nil)
    #expect(MountActions.relativePath(belowVolumes: "/Volumes") == nil)
}

@Test func theSameRootSpelledThroughPrivateIsNotARootMismatch() throws {
    // /tmp is /private/tmp. Lab-found: with the volume mounted under another name, the root
    // given as /private/tmp/... was refused against a saved /tmp/... root.
    let home = try engineTemporaryDirectory()
    let name = "macos-offload-engine-\(UUID().uuidString)"
    let savedRoot = "/tmp/\(name)/offload"
    let givenRoot = "/private/tmp/\(name)/offload"
    let volume = try engineTemporaryDirectory()
    let relocated = StorageConfig(root: "\(volume)/offload", home: home)
    for mount in ManagedMounts.classic(config: relocated) {
        try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true)
    }
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: savedRoot, volumeUUID: "AAAA-1111", volumeRelativePath: "offload"),
        config: StorageConfig(root: savedRoot, home: home),
        fileManager: .default
    )
    let runner = EngineRunner { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "info" else {
            return nil
        }
        return arguments == ["info", "AAAA-1111"]
            ? ProcessResult(exitCode: 0, stdout: "   Volume UUID:               AAAA-1111\n   Mount Point:               \(volume)\n", stderr: "")
            : ProcessResult(exitCode: 0, stdout: "   Volume UUID:               AAAA-1111\n", stderr: "")
    }
    let config = StorageConfig(root: givenRoot, home: home)

    let error = #expect(throws: CommandError.self) {   // nothing really mounts with a fake runner
        _ = try MountActions(runner: runner, state: FakeMountState()).reconcile(config: config, dryRun: false)
    }
    try? engineUnlock(config)

    #expect(error?.message.contains("root mismatch") == false)
    #expect(runner.commands.contains { $0.contains("image attach") && $0.contains(relocated.deviceStoreImage) })
}

// MARK: - the older init/mount/unmount commands and doctor

@Test func legacyMountStopsWhenTheMountTableCannotBeRead() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, _ in
        executable == "/sbin/mount" ? ProcessResult(exitCode: 1, stdout: "", stderr: "mount: boom") : nil
    }

    let error = #expect(throws: CommandError.self) {
        _ = try StorageActions(runner: runner).mount(.devices, config: config, dryRun: false)
    }

    #expect(error?.exitCode == 69)
    #expect(error?.message.contains("cannot read the mount table") == true)
    #expect(!runner.commands.contains { $0.contains("attach") })
}

@Test func legacyCommandsUseDiskutilImage() throws {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let actions = StorageActions(runner: EngineRunner())

    let mountPlan = try actions.mount(.devices, config: config, dryRun: true)
    let unmountPlan = try actions.unmount(.devices, config: config, dryRun: true)
    let initPlan = try actions.initialize(config: config, createImages: true, dryRun: true)

    #expect(mountPlan.contains("/usr/sbin/diskutil image attach --mountPoint \(config.deviceMount) --nobrowse --mountOptions owners \(config.deviceStoreImage)"))
    #expect(unmountPlan == ["not mounted \(config.deviceMount)"])
    #expect(initPlan.contains { $0.hasPrefix("/usr/sbin/diskutil image create blank --format UDSB --size 900g --fs None") })
    #expect(initPlan.contains { $0.hasPrefix("/sbin/newfs_apfs -U ") })
    #expect(!(mountPlan + unmountPlan + initPlan).contains { $0.contains("hdiutil") })
}

@Test func doctorSaysItCannotListImagesInsteadOfClaimingTheyAreNotAttached() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, arguments in
        switch executable {
        case "/sbin/mount":
            return ProcessResult(exitCode: 0, stdout: "/dev/disk7s1 on \(config.deviceMount) (apfs, local, nodev, nosuid, journaled, nobrowse)\n", stderr: "")
        case "/usr/bin/hdiutil" where arguments == ["info"]:
            return ProcessResult(exitCode: 1, stdout: "", stderr: "hdiutil: info failed - boom")
        default:
            return nil
        }
    }

    let report = Doctor(runner: runner).run(config: config, requireShims: false, validateSimctl: false)

    let listable = report.checks.first { $0.label == "Attached disk images are listable" }
    #expect(listable?.status == .fail)
    #expect(listable?.detail?.contains("boom") == true)
    #expect(!report.checks.contains { $0.label.contains("is not attached") || $0.label.contains("is not the managed sparsebundle backend") })
}

@Test func aRelocatedRootThatIsNotOnTheSavedVolumeIsRefused() throws {
    // The lookup by UUID points at a mount point, but the folder below it is on another
    // volume (a symbolic link, or something else mounted there).
    let home = try engineTemporaryDirectory()
    let savedRoot = "/Volumes/macos-offload-test-gone-\(UUID().uuidString)/offload"
    let config = StorageConfig(root: savedRoot, home: home)
    let volume = try engineTemporaryDirectory()
    try FileManager.default.createDirectory(atPath: "\(volume)/offload", withIntermediateDirectories: true)
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: savedRoot, volumeUUID: "AAAA-1111", volumeRelativePath: "offload"),
        config: config,
        fileManager: .default
    )
    let runner = EngineRunner { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "info" else {
            return nil
        }
        return arguments == ["info", "AAAA-1111"]
            ? ProcessResult(exitCode: 0, stdout: "   Volume UUID:               AAAA-1111\n   Mount Point:               \(volume)\n", stderr: "")
            : ProcessResult(exitCode: 0, stdout: "   Volume UUID:               CCCC-3333\n", stderr: "")
    }

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: FakeMountState()).reconcile(config: config, dryRun: false)
    }

    #expect(error?.exitCode == 78)
    #expect(error?.message.contains("UUID mismatch") == true)
    #expect(!runner.commands.contains { $0.contains("image attach") })
}

@Test func effectiveConfigIgnoresASavedIdentityThatBelongsToAnotherRoot() throws {
    let home = try engineTemporaryDirectory()
    let volume = try engineTemporaryDirectory()
    try FileManager.default.createDirectory(atPath: "\(volume)/offload", withIntermediateDirectories: true)
    let savedRoot = "/Volumes/macos-offload-test-gone-\(UUID().uuidString)/offload"
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: savedRoot, volumeUUID: "AAAA-1111", volumeRelativePath: "offload"),
        config: StorageConfig(root: savedRoot, home: home),
        fileManager: .default
    )
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/sbin/diskutil" && arguments.first == "info"
            ? ProcessResult(exitCode: 0, stdout: "   Volume UUID:               AAAA-1111\n   Mount Point:               \(volume)\n", stderr: "") : nil
    }
    let actions = MountActions(runner: runner, state: FakeMountState())
    let other = try engineTemporaryDirectory()

    #expect(actions.effectiveConfig(StorageConfig(root: other, home: home)).root == other)
    #expect(actions.effectiveConfig(StorageConfig(root: savedRoot, home: home)).root == "\(volume)/offload")
    #expect(throws: CommandError.self) {
        _ = try actions.resolvedConfig(StorageConfig(root: other, home: home))
    }
    // Without a saved identity nothing is checked and nothing is written.
    let fresh = StorageConfig(root: other, home: try engineTemporaryDirectory())
    #expect(try actions.resolvedConfig(fresh).root == other)
    #expect(!FileManager.default.fileExists(atPath: fresh.mountConfigurationPath))
}

@Test func anEmptyLeftoverIsNotAReserve() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    try FileManager.default.createDirectory(atPath: config.xcodeRoot, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: config.spaceReservePath, contents: Data())
    let reserve = SpaceReserve(freeBytes: { _ in 100 * megabyte })

    let actions = try reserve.ensure(config: config, bytes: 8 * megabyte, dryRun: false)

    var info = stat()
    #expect(stat(config.spaceReservePath, &info) == 0)
    #expect(Int64(info.st_size) == 8 * megabyte)
    #expect(actions.count == 1)
}

@Test func pathMatchingNeverTouchesTheFileSystem() throws {
    // Resolving symbolic links means a file system call per mount point, and one dead network
    // mount would then hang every mount check.
    let folder = try engineTemporaryDirectory()
    let link = "\(folder)/link"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/usr")
    #expect(!PathMatching.same(link, "/usr"))
    #expect(PathMatching.same("/a/b/", "/a/b"))
    #expect(PathMatching.same("/a/./b/../b", "/a/b"))
}

// MARK: - the production state reader and probe, against a real disposable image

// Only the capability probe is simulated. The fallback runs real hdiutil commands.
private struct LegacyImageRunner: CommandRunning {
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        if executable == "/usr/sbin/diskutil", arguments == ["image", "create", "blank", "--help"] {
            return legacyDiskImageHelp
        }
        return try SystemCommandRunner().run(executable, arguments: arguments, environment: environment)
    }
}

/// Opt-in: creates, attaches and ejects a 64 MB image in a temporary folder.
/// Run with MACOS_OFFLOAD_DISK_TESTS=1. Touches nothing outside that folder.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"), arguments: [false, true])
func theRealStateReaderAndProbeAgreeWithARealImage(_ legacy: Bool) throws {
    let folder = try engineTemporaryDirectory()
    let image = "\(folder)/Probe.sparsebundle"
    let mountPoint = "\(folder)/mount"
    try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
    let runner: CommandRunning = legacy ? LegacyImageRunner() : SystemCommandRunner()
    let tool = DiskImageTool(runner: runner)
    if legacy { try #require(tool.backend == .hdiutil) }
    let state = SystemMountState()

    try tool.create(imagePath: image, size: "64m", volumeName: "OffloadProbe")
    #expect(try state.attachments().attachments(of: image).isEmpty)

    let attach = tool.attachCommand(imagePath: image, mountPoint: mountPoint)
    #expect(try runner.run(attach[0], arguments: Array(attach.dropFirst()), environment: [:]).succeeded)
    defer {
        if (try? state.attachments().contains(imagePath: image, mountedAt: mountPoint)) == true {
            let eject = tool.ejectCommand(target: mountPoint, force: false)
            _ = try? runner.run(eject[0], arguments: Array(eject.dropFirst()), environment: [:])
        }
    }

    let attachment = try #require(try state.attachments().attachments(of: image).first)
    #expect(attachment.wholeDisk != nil)
    #expect(attachment.mountPoints.contains { PathMatching.same($0, mountPoint) })
    #expect(try state.attachments().contains(imagePath: image, mountedAt: mountPoint))
    let entry = try #require(try state.mounts().entry(at: mountPoint))
    #expect(entry.fileSystem == "apfs")
    #expect(!entry.ownersIgnored)
    #expect(attachment.devices.contains(entry.device))

    // The user owns the new volume and can write to it.
    try "ok".write(toFile: "\(mountPoint)/probe.txt", atomically: true, encoding: .utf8)
    #expect(!SystemMountProbe().isDead(mountPoint: mountPoint))
    try SystemVolumeSyncer().sync(mountPoint: mountPoint)

    let eject = tool.ejectCommand(target: mountPoint, force: false)
    #expect(try runner.run(eject[0], arguments: Array(eject.dropFirst()), environment: [:]).succeeded)
    #expect(try state.attachments().attachments(of: image).isEmpty)
    #expect(try state.mounts().entry(at: mountPoint) == nil)
}
