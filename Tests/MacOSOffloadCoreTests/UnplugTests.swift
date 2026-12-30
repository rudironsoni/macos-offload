import Foundation
import Testing
@testable import MacOSOffloadCore

/// Pulls a disposable disk image away from under a mounted component, as an unplugged SSD would
/// go, then connects it at another folder. Touches only temporary folders and never loads the agent.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aDiskPulledWhileInUseComesBackAtAnotherMountPoint() throws {
    let fm = FileManager.default
    let runner = SystemCommandRunner()
    let work = try engineTemporaryDirectory()
    let (disk, first, second) = (work + "/disk.sparseimage", work + "/SSD", work + "/SSD 1")
    for folder in [first, second] { try fm.createDirectory(atPath: folder, withIntermediateDirectories: true) }
    func hdiutil(_ arguments: String...) throws {
        let result = try runner.run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "hdiutil \(arguments.joined(separator: " ")): \(result.stderr)")
    }
    func connect(_ folder: String) throws { try hdiutil("attach", "-nobrowse", "-owners", "on", "-mountpoint", folder, disk) }

    try hdiutil("create", "-quiet", "-size", "10g", "-type", "SPARSE", "-fs", "APFS", "-volname", "OffloadUnplug", disk)
    let config = StorageConfig(root: first + "/offload", home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let marker = config.mountArchivesMount + "/marker"
    defer {
        for root in [first, second] {
            for mount in Components.mounts(ids: ["archives"], config: config.replacingRoot(root + "/offload"))
            where (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
                _ = try? actions.unmount(managedMount: mount, dryRun: false)
            }
            if (try? actions.state.mounts().entry(at: root)) != nil { try? hdiutil("detach", root) }
        }
        try? fm.removeItem(atPath: disk)
    }
    try connect(first)
    try fm.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: ComponentRequest(only: ["archives"]))
    try "kept".write(toFile: marker, atomically: true, encoding: .utf8)
    // Without this check a flush that failed or skipped the image looks like lost data below.
    let flushed = try MountFlusher().flush(config: config)
    try #require(flushed.map(\.path) == [config.mountArchivesMount, config.root] && flushed.allSatisfy { $0.error == nil }, "\(flushed)")

    try detachImage(first, force: true)
    // macOS can answer for the image a little longer, and a mount that answers is never forced
    // out. Try again, as the agent does.
    let end = Date().addingTimeInterval(30)
    repeat {
        #expect(throws: CommandError.self) { try actions.reconcile(config: config, dryRun: false) }
        #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: fm)?.state == .waitingForVolume)
        if try actions.state.mounts().entry(at: config.mountArchivesMount) == nil { break }
        Thread.sleep(forTimeInterval: 0.5)
    } while Date() < end
    try #require(try actions.state.mounts().entry(at: config.mountArchivesMount) == nil)
    // The bare folder refuses files, so nothing lands on the internal disk.
    #expect(throws: (any Error).self) { try "stray".write(toFile: marker, atomically: false, encoding: .utf8) }

    // macOS 15 can take the dead mount away before we do. Then only the image itself remembers it.
    try connect(second)
    let mounted = try actions.reconcile(config: config, dryRun: false)
    #expect(mounted.contains { $0.hasPrefix("check ") } && !mounted.contains { $0.hasPrefix("Warning") }, "\(mounted)")
    #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: fm)?.unchecked == nil)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "kept")
    let image = try #require(Components.mounts(ids: ["archives"], config: config.replacingRoot(second + "/offload")).first)
    #expect(try actions.state.attachments().contains(imagePath: image.imagePath, mountedAt: image.mountPoint))
    _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    #expect(fm.fileExists(atPath: image.imagePath))
}

/// Nothing else can say that the folder is dead, so one answer that sounds alive leaves it in the way.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aFolderOfAPulledDiskIsDeadFromTheFirstQuestionOn() throws {
    let work = try engineTemporaryDirectory()
    let (disk, ssd, folder) = (work + "/disk.sparseimage", work + "/SSD", work + "/folder")
    let image = ssd + "/In.sparsebundle"
    for path in [ssd, folder] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    func hdiutil(_ arguments: String...) throws {
        let result = try SystemCommandRunner().run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "hdiutil \(arguments.joined(separator: " ")): \(result.stderr)")
    }
    let state = SystemMountState()
    var device: String?
    defer {
        // macOS can take the dead image away between the question and the detach. It only has to be gone.
        func isAttached() -> Bool { (try? state.attachments().attachments(of: image).isEmpty) != true }
        if let device, isAttached() {
            _ = try? SystemCommandRunner().run("/usr/bin/hdiutil", arguments: ["detach", "-force", device], environment: [:])
            #expect(!isAttached())
        }
        if (try? state.mounts().entry(at: ssd)) != nil { try? hdiutil("detach", "-force", ssd) }
        try? FileManager.default.removeItem(atPath: work)
    }
    try hdiutil("create", "-quiet", "-size", "1g", "-type", "SPARSE", "-fs", "APFS", "-volname", "OffloadDead", disk)
    try hdiutil("attach", "-nobrowse", "-owners", "on", "-mountpoint", ssd, disk)
    try hdiutil("create", "-quiet", "-size", "200m", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", "OffloadIn", image)
    try hdiutil("attach", "-nobrowse", "-owners", "on", "-mountpoint", folder, image)
    device = try #require(try state.attachments().attachments(of: image).first?.wholeDisk)
    let probe = SystemMountProbe()
    // The question changes the times, so there is something that macOS cannot save any more.
    #expect(!probe.isDead(mountPoint: folder))
    try "new".write(toFile: folder + "/new", atomically: false, encoding: .utf8)

    try detachImage(ssd, force: true)
    for _ in 0..<20 {
        let isDead = probe.isDead(mountPoint: folder)
        // macOS can take it away by itself. Then the bare folder answers.
        guard try state.mounts().entry(at: folder) != nil else { break }
        #expect(isDead)
        usleep(50_000)
    }
}

/// Answers with `next` once, then with what is really attached.
private final class LateState: MountStateReading, @unchecked Sendable {
    private let lock = NSLock()
    private var next: (() throws -> [DiskImageAttachment])?

    init(_ next: @escaping () throws -> [DiskImageAttachment]) { self.next = next }
    func mounts() throws -> [MountEntry] { try SystemMountState().mounts() }
    func attachments() throws -> [DiskImageAttachment] {
        let first = lock.withLock { defer { next = nil }; return next }
        return try first?() ?? SystemMountState().attachments()
    }
}

/// Two disposable images: `image` was left behind by an unplug, `ssd` stands for the disk that
/// comes back and gets the number that `image` had.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
struct ReusedDiskNumberTests {
    private let runner = SystemCommandRunner()
    private let state = SystemMountState()
    private let work: String
    private let mount: ManagedMount
    private let config: StorageConfig
    private let ssd: String
    private var image: String { mount.imagePath }

    init() throws {
        work = try engineTemporaryDirectory()
        config = StorageConfig(root: work + "/root", home: work + "/home")
        mount = try #require(Components.mounts(ids: ["archives"], config: config).first)
        ssd = work + "/ssd.sparsebundle"
        let images = (mount.imagePath as NSString).deletingLastPathComponent
        for folder in [images, mount.mountPoint, work + "/ssd", work + "/other"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for path in [image, ssd] {
            try hdiutil("create", "-quiet", "-size", "50m", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", "OffloadReuse", path)
        }
    }

    private func hdiutil(_ arguments: String...) throws {
        let result = try runner.run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "hdiutil \(arguments.joined(separator: " ")): \(result.stderr)")
    }

    private func attach(_ path: String, at folder: String) throws -> DiskImageAttachment {
        try hdiutil("attach", "-quiet", "-nobrowse", "-owners", "on", "-mountpoint", work + folder, path)
        return try #require(try state.attachments().attachments(of: path).first)
    }

    private func detachAll() {
        for path in [image, ssd] {
            for attached in (try? state.attachments().attachments(of: path)) ?? [] {
                try? detachImage(attached.wholeDisk ?? "", force: true)
            }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    @Test func aReconnectedDiskIsNotEjectedInPlaceOfAnOldImage() throws {
        defer { detachAll() }
        let real = try attach(ssd, at: "/ssd")
        // The old image had the number that the SSD has now.
        let stale = DiskImageAttachment(imagePath: image, devices: real.devices, mountPoints: [])
        let actions = MountActions(state: LateState { [stale] })

        _ = try actions.mount(managedMount: mount, config: config, dryRun: false, rollback: nil)

        #expect(try state.attachments().contains(imagePath: ssd, mountedAt: work + "/ssd"))
        #expect(try state.attachments().contains(imagePath: image, mountedAt: mount.mountPoint))
    }

    @Test(arguments: [false, true])
    func aDiskThatReturnsDuringTheReleaseGetsAnotherNumber(force: Bool) throws {
        // A copy of the image on a disk that is pulled at the worst moment.
        let (disk, folder) = (work + "/disk.sparseimage", work + "/other")
        try hdiutil("create", "-quiet", "-size", "200m", "-type", "SPARSE", "-fs", "APFS", "-volname", "OffloadPulled", disk)
        defer {
            detachAll()
            if (try? state.mounts().entry(at: folder)) != nil { try? hdiutil("detach", "-force", folder) }
            try? FileManager.default.removeItem(atPath: disk)
        }
        try hdiutil("attach", "-quiet", "-nobrowse", "-owners", "on", "-mountpoint", folder, disk)
        let inner = folder + "/image.sparsebundle"
        try FileManager.default.copyItem(atPath: image, toPath: inner)
        let dying = try attach(inner, at: "/home")
        let device = try #require(dying.wholeDisk)
        let returned = LockedBox<DiskImageAttachment?>(nil)
        let late = LateState {
            let before = try state.attachments()
            try detachImage(folder, force: true)
            let new = try attach(ssd, at: "/ssd")
            returned.update { $0 = new }
            return before
        }

        try HeldImageRelease(state: late).release(dying, device: device, force: force)

        #expect(try #require(returned.value).devices.contains(device) == false)
        #expect(try state.attachments().contains(imagePath: ssd, mountedAt: work + "/ssd"))
        #expect(try state.attachments().attachments(of: inner).isEmpty)
    }

    /// Seen on a Mac with a high load: a refusal, and a moment later it worked. The reason must not matter.
    @Test(arguments: [EBUSY, EIO, EPERM]) func aReleaseTriesAgainWhenMacOSRefusesAnUnmount(code: Int32) throws {
        defer { detachAll() }
        let attached = try attach(image, at: "/other")
        let device = try #require(attached.wholeDisk)
        let calls = LockedBox<[Int32]>([])
        var release = HeldImageRelease(state: state)
        release.unmountVolume = { path, flags in
            calls.update { $0.append(flags) }
            return calls.value.count < 3 ? code : HeldImageRelease.unmount(path, flags)
        }
        try release.release(attached, device: device, force: false)
        #expect(calls.value == [0, 0, 0])
        #expect(try state.attachments().attachments(of: image).isEmpty)

        let again = try attach(image, at: "/other")
        release.unmountVolume = { _, _ in code }
        let error = #expect(throws: CommandError.self) {
            try release.release(again, device: try #require(again.wholeDisk), force: false, patience: 1)
        }
        #expect(error?.exitCode == 75 && error?.message.contains(String(cString: strerror(code))) == true)
        #expect(try state.attachments().contains(imagePath: image, mountedAt: work + "/other"))
    }

    @Test func anImageThatIsDamagedAfterALossIsNotMounted() throws {
        defer { detachAll() }
        try MountLifecycleFiles.write(
            snapshot: MountLifecycleSnapshot(state: .waitingForVolume, rootPath: config.root, volumeUUID: nil, mountedIDs: []),
            config: config, fileManager: .default
        )
        MountActions().markForCheck([mount], config: config)
        // Behind the partition table, where APFS starts.
        let band = try FileHandle(forUpdating: URL(fileURLWithPath: image + "/bands/0"))
        try band.seek(toOffset: 20_480)
        try band.write(contentsOf: Data(repeating: 0xA5, count: 1_000_000))
        try band.close()

        let error = #expect(throws: CommandError.self) {
            try MountActions().mount(managedMount: mount, config: config, dryRun: false, rollback: nil)
        }
        #expect(error?.exitCode == 78 && error?.message.contains("archives stays locked") == true, "\(String(describing: error))")
        #expect(try state.attachments().attachments(of: image).isEmpty)
        #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.unchecked == ["archives"])
    }

    /// Only a mount that is proven dead is forced. An open file keeps a live one.
    @Test func aReleaseNeverForcesAFileThatIsOpen() throws {
        defer { detachAll() }
        let attached = try attach(image, at: "/other")
        let open = try #require(fopen(work + "/other/file", "w"))
        let error = #expect(throws: CommandError.self) {
            try HeldImageRelease(state: state).release(attached, device: try #require(attached.wholeDisk), force: false, patience: 0.5)
        }
        #expect(error?.exitCode == 75 && error?.message.contains("busy") == true)
        #expect(try state.attachments().contains(imagePath: image, mountedAt: work + "/other"))
        fclose(open)
        try HeldImageRelease(state: state).release(attached, device: try #require(attached.wholeDisk), force: false)
        #expect(try state.attachments().attachments(of: image).isEmpty)
    }

    @Test func aReleaseStopsWhenTheMacStartsToSleep() throws {
        defer { detachAll() }
        let image = try attach(image, at: "/other")
        let device = try #require(image.wholeDisk)
        #expect(try runner.run("/usr/sbin/diskutil", arguments: ["unmount", work + "/other"], environment: [:]).succeeded)
        let awake = LockedBox(true)
        let late = LateState {
            awake.update { $0 = false }
            return try state.attachments()
        }
        #expect(throws: CommandError.self) {
            try PowerWindow.$current.withValue(PowerWindow(deadline: nil) { awake.value }) {
                try HeldImageRelease(state: late)
                    .release(DiskImageAttachment(imagePath: image.imagePath, devices: image.devices, mountPoints: []), device: device, force: false)
            }
        }
        #expect(try state.attachments().attachments(of: image.imagePath).count == 1)
    }

    @Test func anImageAttachedElsewhereIsReleasedAndMountedWhereItBelongs() throws {
        defer { detachAll() }
        _ = try attach(image, at: "/other")

        // Open files keep it where it is.
        let open = try #require(fopen(work + "/other/file", "w"))
        #expect(throws: CommandError.self) { try MountActions().mount(managedMount: mount, config: config, dryRun: false, rollback: nil) }
        #expect(try state.attachments().contains(imagePath: image, mountedAt: work + "/other"))
        fclose(open)

        _ = try MountActions().mount(managedMount: mount, config: config, dryRun: false, rollback: nil)
        #expect(try state.attachments().contains(imagePath: image, mountedAt: mount.mountPoint))
        #expect(try state.attachments().attachments(of: image).count == 1)
    }
}
