import Foundation
import Testing
@testable import MacOSOffloadCore

// MARK: - a failed mount check is an error, never "not mounted"

@Test func installStopsWhenTheMountTableCannotBeRead() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, _ in
        executable == "/sbin/mount" ? ProcessResult(exitCode: 1, stdout: "", stderr: "mount: boom") : nil
    }

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner).install(
            config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false
        )
    }
    try? engineUnlock(config)
    #expect(error?.message.contains("mount table") == true)
    #expect(!runner.commands.contains { $0.contains("attach") })
    #expect(!FileManager.default.fileExists(atPath: config.mountUserLaunchAgentPath))
}

@Test func installStopsWhenAttachedImagesCannotBeListed() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/bin/hdiutil" && arguments == ["info"]
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "hdiutil: boom") : nil
    }

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner).install(
            config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: true
        )
    }
    #expect(error?.message.contains("attached disk images") == true)
}

@Test func uninstallStopsInsteadOfReportingNotMountedWhenTheMountTableCannotBeRead() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, _ in
        executable == "/sbin/mount" ? ProcessResult(exitCode: 1, stdout: "", stderr: "mount: boom") : nil
    }

    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner).uninstall(config: config, scope: .user, unload: false, dryRun: true)
    }
}

@Test func statusReportsAnUnreadableMountTableAsAFailureWithItsReason() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, _ in
        executable == "/sbin/mount" ? ProcessResult(exitCode: 1, stdout: "", stderr: "mount: boom") : nil
    }

    let report = MountActions(runner: runner).status(config: config, scope: .user)

    #expect(!report.passed)
    #expect(report.checks.contains { $0.status == .fail && ($0.detail?.contains("mount table") ?? false) })
}

// MARK: - diskutil image replaces hdiutil

@Test func installCreatesAndAttachesWithDiskutilImage() throws {
    let root = try engineTemporaryDirectory()
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: root, home: home)

    let actions = try MountActions(runner: EngineRunner()).install(
        config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: true
    )

    #expect(actions.contains {
        $0 == "/usr/sbin/diskutil image attach --mountPoint \(config.deviceMount) --nobrowse --mountOptions owners \(config.deviceStoreImage)"
    })
    #expect(actions.contains {
        $0.hasPrefix("/usr/sbin/diskutil image create blank --format UDSB --size 900g --fs None") && $0.hasSuffix(config.deviceStoreImage)
    })
    #expect(actions.contains { $0.contains("newfs_apfs") && $0.contains("-v XcodeSimulatorDevices") })
    #expect(!actions.contains { $0.contains("hdiutil") })
}

@Test func diskutilImageWithoutFilesystemOptionUsesLegacyBackendBeforeCreatingAnything() throws {
    let runner = EngineRunner { executable, args in
        if executable == "/usr/sbin/diskutil", args == ["image", "create", "blank", "--help"] {
            return legacyDiskImageHelp
        }
        return nil
    }
    let tool = DiskImageTool(runner: runner)
    let image = try engineTemporaryDirectory() + "/Test.sparsebundle"
    let plan = tool.createPlan(imagePath: image, size: "1g", volumeName: "Test")
    let expected = "/usr/bin/hdiutil create -size 1g -type SPARSEBUNDLE -fs APFS -volname Test " + image.shellQuoted
    #expect(plan == [expected])
    #expect(tool.attachCommand(imagePath: image, mountPoint: "/tmp/example").first == "/usr/bin/hdiutil")
    try tool.create(imagePath: image, size: "1g", volumeName: "Test")
    #expect(runner.commands == ["/usr/sbin/diskutil image create blank --help", expected])
}

/// Seen on macOS 15: `hdiutil create` answered "Resource busy" once in many installs.
private func busyCreate(_ refusals: Int, leaves: Bool, isAttached: Bool = false, message: String = "hdiutil: create failed - Resource busy")
    throws -> (tool: DiskImageTool, runner: EngineRunner, image: String) {
    let image = try engineTemporaryDirectory() + "/Test.sparsebundle"
    let left = LockedBox(refusals)
    let runner = EngineRunner { executable, args in
        if executable == "/usr/sbin/diskutil", args == ["image", "create", "blank", "--help"] { return legacyDiskImageHelp }
        if executable == "/usr/bin/hdiutil", args == ["info"] {
            let info = isAttached ? "image-path      : \(image)\n/dev/disk12\tGUID_partition_scheme\t\n" : ""
            return ProcessResult(exitCode: 0, stdout: info, stderr: "")
        }
        guard executable == "/usr/bin/hdiutil", args.first == "create" else { return nil }
        // hdiutil refuses an image that is there already.
        if FileManager.default.fileExists(atPath: image) { return ProcessResult(exitCode: 1, stdout: "", stderr: "hdiutil: create failed - File exists") }
        if left.value > 0 {
            left.update { $0 -= 1 }
            if leaves { try? FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: false) }
            return ProcessResult(exitCode: 1, stdout: "", stderr: message)
        }
        try? FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: false)
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
    return (DiskImageTool(runner: runner, now: { 0 }, createPause: 0), runner, image)
}
private func creates(_ runner: EngineRunner) -> Int { runner.commands.filter { $0.hasPrefix("/usr/bin/hdiutil create") }.count }

@Test(arguments: [false, true]) func anImageIsCreatedAlthoughMacOSIsBusyForAMoment(leaves: Bool) throws {
    let lab = try busyCreate(2, leaves: leaves)
    try lab.tool.create(imagePath: lab.image, size: "1g", volumeName: "Test")
    #expect(creates(lab.runner) == 3)
    #expect(FileManager.default.fileExists(atPath: lab.image))
}

@Test func aBusyCreateGivesUpAndOtherErrorsEndItAtOnce() throws {
    let busy = try busyCreate(1_000, leaves: true)
    #expect(throws: CommandError.self) { try busy.tool.create(imagePath: busy.image, size: "1g", volumeName: "Test") }
    #expect(creates(busy.runner) == 5)
    let full = try busyCreate(1_000, leaves: false, message: "hdiutil: create failed - No space left on device")
    #expect(throws: CommandError.self) { try full.tool.create(imagePath: full.image, size: "1g", volumeName: "Test") }
    #expect(creates(full.runner) == 1)
}

/// What was there before, or what macOS still has attached, is not ours to delete.
@Test func aBusyCreateDeletesNothingThatIsNotItsOwn() throws {
    let attached = try busyCreate(1, leaves: true, isAttached: true)
    let error = #expect(throws: CommandError.self) { try attached.tool.create(imagePath: attached.image, size: "1g", volumeName: "Test") }
    #expect(error?.message.contains(attached.image) == true)
    #expect(FileManager.default.fileExists(atPath: attached.image))
    #expect(creates(attached.runner) == 1)
    let old = try busyCreate(1, leaves: false)
    try FileManager.default.createDirectory(atPath: old.image, withIntermediateDirectories: false)
    try "mine".write(toFile: old.image + "/file", atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) { try old.tool.create(imagePath: old.image, size: "1g", volumeName: "Test") }
    #expect(FileManager.default.fileExists(atPath: old.image + "/file"))
}

@Test func installFallsBackToHdiutilWhereDiskutilImageDoesNotExist() throws {
    let root = try engineTemporaryDirectory()
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: root, home: home)
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/sbin/diskutil" && arguments.first == "image"
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "did not recognize verb") : nil
    }

    let actions = try MountActions(runner: runner).install(
        config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: true
    )

    #expect(actions.contains { $0.hasPrefix("/usr/bin/hdiutil create") && $0.contains("-type SPARSEBUNDLE") })
    #expect(actions.contains { $0.hasPrefix("/usr/bin/hdiutil attach \(config.deviceStoreImage) -mountpoint \(config.deviceMount)") })
}

// MARK: - stale attachments

@Test func staleAttachmentOfAnExistingImageIsEjectedWithoutForceBeforeAttach() throws {
    // Not mounted is no proof of a leftover: someone may be repairing the image. No force.
    let (config, _) = try engineFixture()
    let info = """
    image-path      : \(config.deviceStoreImage)
    /dev/disk12\tGUID_partition_scheme\t
    /dev/disk13s1\t41504653-0000-11AA-AA11-00306543ECAC\t
    """
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/bin/hdiutil" && arguments == ["info"] ? ProcessResult(exitCode: 0, stdout: info, stderr: "") : nil
    }

    let actions = try MountActions(runner: runner).repair(
        config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: true
    )

    let eject = try #require(actions.firstIndex(of: "/usr/sbin/diskutil eject /dev/disk12"))
    let attach = try #require(actions.firstIndex { $0.contains("image attach") && $0.contains(config.deviceStoreImage) })
    #expect(eject < attach)
    #expect(!actions.contains { $0.contains("eject force") })
}

@Test func attachmentMountedSomewhereElseIsEjectedWithoutForce() throws {
    let (config, _) = try engineFixture()
    let info = """
    image-path      : \(config.deviceStoreImage)
    /dev/disk12\tGUID_partition_scheme\t
    /dev/disk13s1\t41504653-0000-11AA-AA11-00306543ECAC\t/Volumes/XcodeSimulatorDevices
    """
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/bin/hdiutil" && arguments == ["info"] ? ProcessResult(exitCode: 0, stdout: info, stderr: "") : nil
    }

    let actions = try MountActions(runner: runner).repair(
        config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: true
    )

    #expect(actions.contains("/usr/sbin/diskutil eject /dev/disk12"))
    #expect(!actions.contains("/usr/sbin/diskutil eject force /dev/disk12"))
}

// MARK: - locked bare mount folders

@Test func bareMountFolderIsLockedBeforeTheImageIsAttached() throws {
    let (config, _) = try engineFixture()

    // The fake runner never really mounts, so reconcile fails at verification. The folder
    // must already be read-only by then: that is the state an unplugged disk leaves behind.
    let modesAtAttach = LockedBox<[Int]>([])
    let runner = EngineRunner { executable, arguments in
        if executable == "/usr/sbin/diskutil", arguments.prefix(2) == ["image", "attach"], let index = arguments.firstIndex(of: "--mountPoint") {
            modesAtAttach.update { $0.append((try? enginePermissions(arguments[index + 1])) ?? -1) }
        }
        return nil
    }
    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner).reconcile(config: config, dryRun: false)
    }

    #expect(modesAtAttach.value == [0o555, 0o555, 0o555])
    for mount in ManagedMounts.classic(config: config) {
        #expect(try enginePermissions(mount.mountPoint) == 0o555, "\(mount.id)")
        #expect(!FileManager.default.createFile(atPath: "\(mount.mountPoint)/stray", contents: Data()), "\(mount.id)")
    }
    try engineUnlock(config)
}

@Test func uninstallMakesTheBareMountFoldersWritableAgain() throws {
    let (config, _) = try engineFixture()
    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: EngineRunner()).reconcile(config: config, dryRun: false)
    }

    _ = try MountActions(runner: EngineRunner()).uninstall(config: config, scope: .user, unload: false, dryRun: false)

    for mount in ManagedMounts.classic(config: config) {
        #expect(try enginePermissions(mount.mountPoint) == 0o755, "\(mount.id)")
    }
}

// MARK: - volume identity

@Test func rootInASubfolderTakesItsUUIDFromTheVolumeThatHoldsIt() throws {
    let (config, _) = try engineFixture()
    let runner = EngineRunner { executable, arguments in
        guard executable == "/usr/sbin/diskutil", arguments.first == "info", let target = arguments.last else {
            return nil
        }
        // Like the real tool: a plain folder is not a disk, a device node or mount point is.
        return target == config.root
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "Could not find disk: \(target)")
            : diskInfo(["VolumeUUID": "REAL-UUID"])
    }

    #expect(throws: CommandError.self) {   // still fails later: nothing really mounts
        _ = try MountActions(runner: runner).reconcile(config: config, dryRun: false)
    }
    try engineUnlock(config)

    let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default)
    #expect(saved?.volumeUUID == "REAL-UUID")
    #expect(saved?.rootPath == config.root)
}

// MARK: - helpers

func engineFixture() throws -> (StorageConfig, String) {
    let root = try engineTemporaryDirectory()
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: root, home: home)
    for mount in ManagedMounts.user(config: config) {
        try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: mount.mountPoint, withIntermediateDirectories: true)
    }
    return (config, home)
}

/// Detaches a real image, by its folder or device. macOS itself can keep one busy for a moment, for
/// example to index it, and can report "busy" for one that is gone.
func detachImage(_ target: String, force: Bool = false) throws {
    let state = SystemMountState()
    func attached() throws -> DiskImageAttachment? {
        try state.attachments().first { $0.devices.contains(target) || $0.mountPoints.contains { PathMatching.same($0, target) } }
    }
    guard let image = try attached(), let device = image.wholeDisk else { throw CommandError("no image at \(target)") }
    let deadline = Date().addingTimeInterval(20)
    while true {
        let result = try SystemCommandRunner().run("/usr/bin/hdiutil", arguments: ["detach"] + (force ? ["-force"] : []) + [device])
        // The number can belong to another image by now.
        if try result.succeeded || !state.attachments().contains(where: { $0.imagePath == image.imagePath && $0.devices.contains(device) }) { return }
        guard Date() < deadline else { throw CommandError("hdiutil detach \(target): \(result.stderr)") }
        usleep(200_000)
    }
}

func engineTemporaryDirectory() throws -> String {
    let path = "\(testFolder)macos-offload-engine-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return URL(fileURLWithPath: path).standardizedFileURL.path
}

func enginePermissions(_ path: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

/// Tests leave temporary folders behind; make them deletable again.
func engineUnlock(_ config: StorageConfig) throws {
    for mount in ManagedMounts.classic(config: config) {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mount.mountPoint)
    }
    for mount in ManagedMounts.catalogue(config: config) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mount.mountPoint)
    }
}

// The macOS 15 runner supports the image verb but rejects --fs None.
let legacyDiskImageHelp = ProcessResult(exitCode: 0, stdout: """
    Usage: diskutil image create blank [--encrypt] [--verbose] [--stdinpassphrase] [--plist] [--format <format>] --size <size> [--volumeName <volumeName>] <image-path>
    """, stderr: "")

func modernDiskImageHelp(_ executable: String, _ arguments: [String]) -> ProcessResult? {
    guard executable == "/usr/sbin/diskutil", arguments == ["image", "create", "blank", "--help"] else { return nil }
    return ProcessResult(exitCode: 0, stdout: "USAGE: diskutil image create blank [--fs <fs>] <image-path>", stderr: "")
}

final class EngineRunner: CommandRunning, @unchecked Sendable {
    typealias Handler = @Sendable (String, [String]) -> ProcessResult?
    private let lock = NSLock()
    private var recorded: [String] = []
    private let handler: Handler

    init(handler: @escaping Handler = { _, _ in nil }) {
        self.handler = handler
    }

    var commands: [String] {
        lock.withLock { recorded }
    }

    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        lock.withLock { recorded.append(([executable] + arguments).joined(separator: " ")) }
        if let result = handler(executable, arguments) ?? modernDiskImageHelp(executable, arguments) { return result }
        if executable == "/bin/ps" {
            return ProcessResult(exitCode: 0, stdout: "\(getuid()) 111 /bin/test\n", stderr: "")
        }
        let missingAgent = executable == "/bin/launchctl" && arguments.first == "print"
        return ProcessResult(exitCode: missingAgent ? 113 : 0, stdout: "", stderr: "")
    }
}

// MARK: - the disk is gone

@Test func attachmentsAreForceEjectedWhenTheDiskIsGone() throws {
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)", home: home)
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk13s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: config.deviceStoreImage, devices: ["/dev/disk12", "/dev/disk13s1"], mountPoints: [config.deviceMount])]
    )
    let runner = EngineRunner()
    let actions = MountActions(runner: runner, state: state, probe: StaticMountProbe(dead: [config.deviceMount]))

    let error = #expect(throws: CommandError.self) {
        _ = try actions.reconcile(config: config, dryRun: false)
    }

    #expect(error?.message.contains("not available") == true)
    #expect(runner.commands.contains("/usr/sbin/diskutil eject force /dev/disk12"))
    #expect(actions.status(config: config, scope: .user).lifecycle?.state == .waitingForVolume)
}

@Test func deadAttachmentFromAnotherPathIsReleasedWhenTheDiskIsGone() throws {
    // The volume was mounted under another name when it was pulled, so the dead attachment
    // carries a path this configuration has never seen.
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)", home: home)
    let elsewhere = "/Volumes/macos-offload-test-other-\(UUID().uuidString)/Xcode/XcodeDefaults/DerivedData.sparsebundle"
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk21s1", mountPoint: config.mountDerivedDataMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [
            DiskImageAttachment(imagePath: elsewhere, devices: ["/dev/disk20", "/dev/disk21s1"], mountPoints: [config.mountDerivedDataMount]),
            DiskImageAttachment(imagePath: "/Volumes/unrelated-\(UUID().uuidString)/Photos.sparsebundle", devices: ["/dev/disk30"], mountPoints: [])
        ]
    )
    let runner = EngineRunner()

    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state, probe: StaticMountProbe(dead: [config.mountDerivedDataMount]))
            .reconcile(config: config, dryRun: false)
    }

    #expect(runner.commands.contains("/usr/sbin/diskutil eject force /dev/disk20"))
    #expect(!runner.commands.contains { $0.contains("/dev/disk30") })
}

@Test func deadMountOnAManagedFolderIsReleasedBeforeAttachInsteadOfBlockingForever() throws {
    let (config, _) = try engineFixture()
    let dead = "/Volumes/macos-offload-test-other-\(UUID().uuidString)/Xcode/CoreSimulator/DeviceSet.sparsebundle"
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk21s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: dead, devices: ["/dev/disk20", "/dev/disk21s1"], mountPoints: [config.deviceMount])]
    )

    let runner = EngineRunner()

    #expect(throws: CommandError.self) {   // the fake runner mounts nothing, so verification fails
        _ = try MountActions(runner: runner, state: state, probe: StaticMountProbe(dead: [config.deviceMount]))
            .reconcile(config: config, dryRun: false)
    }
    try engineUnlock(config)

    let eject = try #require(runner.commands.firstIndex(of: "/usr/sbin/diskutil eject force /dev/disk20"))
    let attach = try #require(runner.commands.firstIndex { $0.contains(" attach ") && $0.contains(config.deviceStoreImage) })
    #expect(eject < attach)
}

@Test func liveMountFromAnotherBackendStillBlocksAndIsNeverEjected() throws {
    let (config, _) = try engineFixture()
    let other = try engineTemporaryDirectory() + "/Other.sparsebundle"
    try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk21s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: other, devices: ["/dev/disk20", "/dev/disk21s1"], mountPoints: [config.deviceMount])]
    )
    let runner = EngineRunner()

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state).reconcile(config: config, dryRun: false)
    }

    #expect(error?.message.contains("different backend") == true)
    #expect(!runner.commands.contains { $0.contains("eject") })
    try engineUnlock(config)
}

struct FakeMountState: MountStateReading {
    let mountEntries: [MountEntry]
    let imageAttachments: [DiskImageAttachment]

    init(mounts: [MountEntry] = [], attachments: [DiskImageAttachment] = []) {
        mountEntries = mounts
        imageAttachments = attachments
    }

    func mounts() throws -> [MountEntry] { mountEntries }
    func attachments() throws -> [DiskImageAttachment] { imageAttachments }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value { lock.withLock { stored } }

    func update(_ change: (inout Value) -> Void) {
        lock.withLock { change(&stored) }
    }
}

// MARK: - a missing image file is not proof that a mount is dead

@Test func aLiveMountWhoseImagePathIsGoneIsNeverEjected() throws {
    // The volume was renamed while its images were mounted: the recorded path is gone, the
    // mount is alive and in use.
    let (config, _) = try engineFixture()
    let renamed = "/Volumes/macos-offload-test-old-\(UUID().uuidString)/Xcode/CoreSimulator/DeviceSet.sparsebundle"
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk21s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: renamed, devices: ["/dev/disk20", "/dev/disk21s1"], mountPoints: [config.deviceMount])]
    )
    let runner = EngineRunner()

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state, probe: StaticMountProbe()).reconcile(config: config, dryRun: false)
    }
    try? engineUnlock(config)

    #expect(error?.exitCode == 69, "the other parts, which this fake never mounts, can work later")
    #expect(error?.message.contains("different backend") == true)
    #expect(error?.message.contains("renamed") == true)
    #expect(!runner.commands.contains { $0.contains("eject") })
}

@Test func aLiveMountSurvivesWhenTheRootCannotBeFound() throws {
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)", home: home)
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk13s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: config.deviceStoreImage, devices: ["/dev/disk12", "/dev/disk13s1"], mountPoints: [config.deviceMount])]
    )
    let runner = EngineRunner()

    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state, probe: StaticMountProbe()).reconcile(config: config, dryRun: false)
    }

    #expect(!runner.commands.contains { $0.contains("eject") })
}

@Test func whenTheDiskIsGoneOnlyThisInstallsLeftoversAreTouched() throws {
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)", home: home)
    let foreignSameSuffix = "/Volumes/macos-offload-test-other-\(UUID().uuidString)/Xcode/XcodeDefaults/DerivedData.sparsebundle"
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk41s1", mountPoint: "/Volumes/SomewhereElse", fileSystem: "apfs", ownersIgnored: false)],
        attachments: [
            // Same path ending, mounted somewhere unrelated: not ours to touch.
            DiskImageAttachment(imagePath: foreignSameSuffix, devices: ["/dev/disk40", "/dev/disk41s1"], mountPoints: ["/Volumes/SomewhereElse"]),
            // Our image, attached but not mounted: a leftover. Plain eject, never force.
            DiskImageAttachment(imagePath: config.mountArchivesImage, devices: ["/dev/disk50"], mountPoints: [])
        ]
    )
    let runner = EngineRunner()

    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state, probe: StaticMountProbe(dead: ["/Volumes/SomewhereElse"]))
            .reconcile(config: config, dryRun: false)
    }

    #expect(runner.commands.contains("/usr/sbin/diskutil eject /dev/disk50"))
    #expect(!runner.commands.contains { $0.contains("/dev/disk40") })
    #expect(!runner.commands.contains { $0.contains("eject force") })
}

@Test func aDeadMountOfTheConfiguredImageIsReplacedAfterAQuickReplug() throws {
    // Pulled and back at the same path before the agent noticed: the old attachment is listed
    // with the right image path, but it is dead.
    let (config, _) = try engineFixture()
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk13s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: config.deviceStoreImage, devices: ["/dev/disk12", "/dev/disk13s1"], mountPoints: [config.deviceMount])]
    )
    let runner = EngineRunner()

    _ = try? MountActions(runner: runner, state: state, probe: StaticMountProbe(dead: [config.deviceMount]))
        .reconcile(config: config, dryRun: false)
    try? engineUnlock(config)

    let eject = try #require(runner.commands.firstIndex(of: "/usr/sbin/diskutil eject force /dev/disk12"))
    let attach = try #require(runner.commands.firstIndex { $0.contains(" attach ") && $0.contains(config.deviceStoreImage) })
    #expect(eject < attach)
}

/// Seen on macOS 15: the disk came back at another place before the image of the last place was
/// released. macOS then found "no mountable file systems" in the same image, again and again.
@Test func aLeftoverFromAnEarlierPlaceOfTheDiskIsReleasedBeforeTheAttach() throws {
    let (config, _) = try engineFixture()
    let gone = "/Volumes/macos-offload-test-old-\(UUID().uuidString)"
    let alive = try engineTemporaryDirectory() + "/Xcode/CoreSimulator/DeviceSet.sparsebundle"
    try FileManager.default.createDirectory(atPath: alive, withIntermediateDirectories: true)
    let state = FakeMountState(attachments: [
        DiskImageAttachment(imagePath: gone + "/Xcode/CoreSimulator/DeviceSet.sparsebundle", devices: ["/dev/disk20", "/dev/disk21s1"], mountPoints: []),
        // Not ours to touch: another image, an image that still exists, and one that is mounted.
        DiskImageAttachment(imagePath: gone + "/Photos.sparsebundle", devices: ["/dev/disk30"], mountPoints: []),
        DiskImageAttachment(imagePath: alive, devices: ["/dev/disk40"], mountPoints: []),
        DiskImageAttachment(imagePath: gone + "/copy/Xcode/CoreSimulator/DeviceSet.sparsebundle", devices: ["/dev/disk50"], mountPoints: ["/Volumes/SomewhereElse"])
    ])
    let runner = EngineRunner()

    _ = try? MountActions(runner: runner, state: state, probe: StaticMountProbe()).reconcile(config: config, dryRun: false)
    try? engineUnlock(config)

    let eject = try #require(runner.commands.firstIndex(of: "/usr/sbin/diskutil eject /dev/disk20"))
    let attach = try #require(runner.commands.firstIndex { $0.contains("image attach") && $0.contains(config.deviceStoreImage) })
    #expect(eject < attach)
    #expect(!runner.commands.contains { $0.contains("eject force") })
    for device in ["/dev/disk30", "/dev/disk40", "/dev/disk50"] {
        #expect(!runner.commands.contains { $0.contains(device) }, "\(device)")
    }
}

/// The message names the image that is in the way, not what macOS says about the new one.
@Test func aLeftoverThatStaysIsNamed() throws {
    let (config, _) = try engineFixture()
    let old = "/Volumes/macos-offload-test-old-\(UUID().uuidString)/Xcode/CoreSimulator/DeviceSet.sparsebundle"
    let state = FakeMountState(attachments: [DiskImageAttachment(imagePath: old, devices: ["/dev/disk20"], mountPoints: [])])
    let runner = EngineRunner { _, arguments in
        arguments.first == "eject" ? ProcessResult(exitCode: 1, stdout: "", stderr: "in use") : nil
    }

    let error = #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state, probe: StaticMountProbe()).reconcile(config: config, dryRun: false)
    }
    try? engineUnlock(config)
    #expect(error?.message.contains("cannot release \(old)") == true, "\(error?.message ?? "")")
    #expect(!runner.commands.contains { $0.contains("image attach") && $0.contains(config.deviceStoreImage) })
}

@Test func aDryRunNeverProbesOrEjects() throws {
    let (config, _) = try engineFixture()
    let gone = "/Volumes/macos-offload-test-old-\(UUID().uuidString)/Xcode/CoreSimulator/DeviceSet.sparsebundle"
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk21s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: gone, devices: ["/dev/disk20", "/dev/disk21s1"], mountPoints: [config.deviceMount])]
    )
    struct ExplodingProbe: MountProbing {
        func isDead(mountPoint: String) -> Bool {
            Issue.record("a dry run must not probe \(mountPoint)")
            return true
        }
    }
    let runner = EngineRunner()

    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: runner, state: state, probe: ExplodingProbe()).repair(
            config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: true
        )
    }
    #expect(!runner.commands.contains { $0.contains("eject") })
}

@Test func theProbeCallsALiveFolderAliveAndOnlyDeviceErrorsDead() throws {
    let folder = try engineTemporaryDirectory()
    #expect(!SystemMountProbe().isDead(mountPoint: folder))
    #expect(!SystemMountProbe().isDead(mountPoint: "\(folder)/missing"))   // unknown is alive
    #expect(SystemMountProbe.meansDead(ENXIO) && SystemMountProbe.meansDead(EIO) && SystemMountProbe.meansDead(ENODEV))
    #expect(!SystemMountProbe.meansDead(ENOENT) && !SystemMountProbe.meansDead(EACCES) && !SystemMountProbe.meansDead(EPERM))
    // Once the folder is open, these are about the image file below it. macOS 26 said "not a directory"
    // for minutes after a pull while a simulator ran from the folder.
    #expect(SystemMountProbe.answerMeansDead(ENOTDIR) && SystemMountProbe.answerMeansDead(ENOENT) && SystemMountProbe.answerMeansDead(EBADF))
    #expect(![EACCES, EPERM, EINTR, ENOSPC, EROFS, EINVAL, ENOTSUP, EBUSY].contains(where: SystemMountProbe.answerMeansDead))
    #expect(!SystemMountProbe.meansDead(ENOTDIR))
}

// MARK: - folders locked when the disk goes away, unlocked by uninstall

@Test func emptyBareFoldersAreLockedWhenTheDiskIsFoundGone() throws {
    // An install made by 0.3.3 has writable folders under its mounts.
    let home = try engineTemporaryDirectory()
    let config = StorageConfig(root: "/Volumes/macos-offload-test-gone-\(UUID().uuidString)", home: home)
    for mount in ManagedMounts.classic(config: config) {
        try FileManager.default.createDirectory(atPath: mount.mountPoint, withIntermediateDirectories: true)
    }
    try "mine".write(toFile: "\(config.mountArchivesMount)/keep.txt", atomically: true, encoding: .utf8)

    #expect(throws: CommandError.self) {
        _ = try MountActions(runner: EngineRunner(), state: FakeMountState()).reconcile(config: config, dryRun: false)
    }

    #expect(try enginePermissions(config.deviceMount) == 0o555)
    #expect(try enginePermissions(config.mountDerivedDataMount) == 0o555)
    // A folder with data in it is left exactly as it is.
    #expect(try enginePermissions(config.mountArchivesMount) == 0o755)
    #expect(FileManager.default.fileExists(atPath: "\(config.mountArchivesMount)/keep.txt"))
    try engineUnlock(config)
}

@Test func uninstallGoesOnAfterOneFailedUnmountAndUnlocksTheRest() throws {
    let (config, _) = try engineFixture()
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: "local:" + config.root),
                                  config: config, fileManager: .default)
    for mount in ManagedMounts.classic(config: config) {
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: mount.mountPoint)
    }
    // Devices is mounted and its eject fails (busy). The other two are bare and locked.
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk13s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: config.deviceStoreImage, devices: ["/dev/disk12", "/dev/disk13s1"], mountPoints: [config.deviceMount])]
    )
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/sbin/diskutil" && arguments.first == "eject"
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "Volume failed to eject: in use") : nil
    }

    var actions = MountActions(runner: runner, state: state)
    actions.ejectPatience = 0
    let error = #expect(throws: CommandError.self) {
        _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    }

    #expect(error?.message.contains("in use") == true)
    #expect(try enginePermissions(config.mountDerivedDataMount) == 0o755)
    #expect(try enginePermissions(config.mountArchivesMount) == 0o755)
    try engineUnlock(config)
}

// MARK: - the reserve never blocks an install

@Test func aFailingReserveIsANoteNotAFailedInstall() throws {
    let (config, _) = try engineFixture()
    let state = FakeMountState(
        mounts: ManagedMounts.user(config: config).map {
            MountEntry(device: "/dev/disk9s1", mountPoint: $0.mountPoint, fileSystem: "apfs", ownersIgnored: false)
        },
        attachments: ManagedMounts.user(config: config).map {
            DiskImageAttachment(imagePath: $0.imagePath, devices: ["/dev/disk9"], mountPoints: [$0.mountPoint])
        }
    )
    let reserve = SpaceReserve(freeBytes: { _ in throw CommandError("cannot read free space: boom", exitCode: 74) })
    let actions = MountActions(runner: EngineRunner(), state: state, reserve: reserve)

    // Everything that is attached, also what this Mac does not use.
    let request = ComponentRequest(only: ManagedMounts.user(config: config).map(\.id))
    let result = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false, components: request)

    #expect(result.contains { $0.hasPrefix("skipped the free-space reserve") && $0.contains("boom") })
    #expect(FileManager.default.fileExists(atPath: config.mountUserLaunchAgentPath))
    #expect(actions.status(config: config, scope: .user).lifecycle?.state == .ready)
}

@Test func phaseSixStopsZombieInProvenDeadSetBeforeReleasingIt() throws {
    let (config, _) = try engineFixture()
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk13s1", mountPoint: config.deviceMount, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: config.deviceStoreImage, devices: ["/dev/disk12", "/dev/disk13s1"], mountPoints: [config.deviceMount])]
    )
    let shutdown = LockedBox(false)
    let runner = EngineRunner { exe, args in
        if exe == "/usr/bin/xcrun" {
            if args.contains("shutdown") { shutdown.update { $0 = true } }
            let state = shutdown.value ? "Shutdown" : "Booted"
            return ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios":[{"udid":"A","state":"\#(state)"}]}}"#, stderr: "")
        }
        return nil
    }
    let actions = MountActions(runner: runner, state: state, probe: StaticMountProbe(dead: [config.deviceMount]))
    _ = try? actions.reconcile(config: config, dryRun: false)
    let stop = try #require(runner.commands.firstIndex(of: "/usr/bin/xcrun simctl --set \(config.deviceMount) shutdown A"))
    let eject = try #require(runner.commands.firstIndex(of: "/usr/sbin/diskutil eject force /dev/disk12"))
    #expect(stop < eject)
    #expect(runner.commands[(stop + 1)..<eject].contains("/usr/bin/xcrun simctl --set \(config.deviceMount) list devices -j"))
    #expect(!runner.commands.contains { $0.contains("delete") || $0.contains("shutdown all") })
}
