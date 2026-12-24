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
    }
    try connect(first)
    try fm.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: ComponentRequest(only: ["archives"]))
    try "kept".write(toFile: marker, atomically: true, encoding: .utf8)
    _ = try MountFlusher().flush(config: config)

    try hdiutil("detach", "-force", first)
    #expect(throws: CommandError.self) { try actions.reconcile(config: config, dryRun: false) }
    #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: fm)?.state == .waitingForVolume)
    #expect(try actions.state.mounts().entry(at: config.mountArchivesMount) == nil)
    // The bare folder refuses files, so nothing lands on the internal disk.
    #expect(throws: (any Error).self) { try "stray".write(toFile: marker, atomically: false, encoding: .utf8) }

    try connect(second)
    _ = try actions.reconcile(config: config, dryRun: false)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "kept")
    let image = try #require(Components.mounts(ids: ["archives"], config: config.replacingRoot(second + "/offload")).first)
    #expect(try actions.state.attachments().contains(imagePath: image.imagePath, mountedAt: image.mountPoint))
    _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    #expect(fm.fileExists(atPath: image.imagePath))
}
