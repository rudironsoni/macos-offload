import Foundation
import Testing
@testable import MacOSOffloadCore

@Test func onlyARealVolumeIsWatched() throws {
    let listener = try #require(DiskApprovalListener { _ in nil })
    #expect(!listener.isWatching)
    // Without a match macOS would ask about every disk.
    for saved in [nil, "local:/tmp/x", "", "nonsense"] {
        listener.watch(saved)
        #expect(!listener.isWatching)
    }
    listener.watch("56C1B398-3D14-49DA-9998-5007117C8367")
    #expect(listener.isWatching)
    listener.watch(nil)
    #expect(!listener.isWatching)
}

@Test func theDiskBelowAVolumeIsFoundWithoutAskingMacOS() throws {
    let device = try #require(EjectHooks().volume("/System/Volumes/Data")?.device)
    let chain = DiskFamily.chain("/dev/" + device)
    #expect(chain.first == device && chain.count > 2, "\(chain)")
    let siblings = DiskFamily.siblings(of: device, in: try SystemMountState().mounts())
    #expect(siblings.contains { $0.mountPoint == "/System/Volumes/VM" || $0.mountPoint == "/System/Volumes/Preboot" })
    #expect(!siblings.contains { $0.mountPoint == "/System/Volumes/Data" })
    #expect(DiskFamily.chain("disk98765s1").isEmpty)
}

/// Two disposable disks. The listener is asked about its own and not about the other, macOS gets the
/// text of a refusal, and the agent can eject a disk itself.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func macOSAsksAboutTheSavedDiskAndGetsTheText() throws {
    let runner = SystemCommandRunner()
    let work = try engineTemporaryDirectory()
    var folders: [String] = []
    func run(_ tool: String, _ arguments: String...) throws -> ProcessResult { try runner.run(tool, arguments: arguments, environment: [:]) }
    defer {
        for folder in folders where (try? SystemMountState().mounts().entry(at: folder)) != nil { _ = try? run("/usr/bin/hdiutil", "detach", folder) }
        for name in ["One", "Two"] { try? FileManager.default.removeItem(atPath: work + "/\(name).sparseimage") }
    }
    func disk(_ name: String) throws -> VolumeInfo {
        let folder = work + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try #require(run("/usr/bin/hdiutil", "create", "-quiet", "-size", "200m", "-type", "SPARSE", "-fs", "APFS", "-volname", name, folder + ".sparseimage").succeeded)
        try #require(run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", folder, folder + ".sparseimage").succeeded)
        folders.append(folder)
        return try #require(try VolumeInfo.read(folder, runner: runner))
    }
    let (own, other) = (try disk("One"), try disk("Two"))
    let asked = LockedBox<[String]>([])
    let refuses = LockedBox(true)
    let listener = try #require(DiskApprovalListener { device in
        asked.update { $0.append(device) }
        return refuses.value ? "Editor has a file open" : nil
    })
    listener.watch(own.VolumeUUID)

    #expect(try run("/usr/sbin/diskutil", "eject", folders[1]).succeeded)
    #expect(asked.value.isEmpty, "asked about \(asked.value), and the other disk was \(other.VolumeUUID ?? "")")
    let refused = try run("/usr/sbin/diskutil", "eject", folders[0])
    #expect(!refused.succeeded)
    // diskutil names the process and leaves out its text, so the agent also sends a notification.
    #expect(refused.stderr.contains("dissented by PID \(getpid())"), "\(refused)")
    let device = try #require(EjectHooks().volume(folders[0])?.device)
    #expect(asked.value.allSatisfy { $0 == device } && !asked.value.isEmpty)
    #expect(DiskEjector().eject(device)?.contains("Editor has a file open") == true)
    refuses.update { $0 = false }
    #expect(DiskEjector().eject(device) == nil)
    #expect(try SystemMountState().mounts().entry(at: folders[0]) == nil)
    #expect(try SystemMountState().attachments().attachments(of: folders[0] + ".sparseimage").isEmpty)
}
