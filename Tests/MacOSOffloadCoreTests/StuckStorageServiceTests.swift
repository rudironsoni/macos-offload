import Foundation
import Testing
@testable import MacOSOffloadCore

// Seen on macOS 27.3: while a password window of `diskutil image attach` is open, storagekitd answers
// nobody. `diskutil list`, `image` and `eject` then wait, while hdiutil, `diskutil info` and Disk
// Arbitration still work.

private let noAnswer = ProcessResult(exitCode: 124, stdout: "", stderr: "command timed out after 10.0 seconds\n")
private let probe = ["image", "create", "blank", "--help"]

@Test func aStuckStorageServiceIsNoticedAfterTheAgentStarted() {
    let stuck = LockedBox(false)
    let clock = LockedBox<TimeInterval>(0)
    let runner = EngineRunner { executable, arguments in
        guard arguments == probe else { return nil }
        return stuck.value ? noAnswer : modernDiskImageHelp(executable, arguments)
    }
    let tool = DiskImageTool(runner: runner, now: { clock.value })
    #expect(tool.backend == .diskutil)
    stuck.update { $0 = true }
    clock.update { $0 += 60 }
    #expect(tool.backend == .hdiutil)
    // Images in one round do not wait for it again and again.
    let asked = runner.commands.count
    clock.update { $0 += 5 }
    #expect(tool.backend == .hdiutil)
    #expect(runner.commands.count == asked)
    stuck.update { $0 = false }
    clock.update { $0 += 600 }
    #expect(tool.backend == .diskutil)
}

@Test func anOldMacIsAskedOnlyOnce() {
    let clock = LockedBox<TimeInterval>(0)
    let runner = EngineRunner { _, arguments in arguments == probe ? legacyDiskImageHelp : nil }
    let tool = DiskImageTool(runner: runner, now: { clock.value })
    for _ in 0..<3 {
        #expect(tool.backend == .hdiutil)
        clock.update { $0 += 3600 }
    }
    #expect(runner.commands.count == 1)
}

/// It can also stop between the question and the attach.
@Test(arguments: [false, true])
func anAttachWithoutAnAnswerIsDoneByHdiutil(_ attachedAnyway: Bool) throws {
    let runner = EngineRunner { executable, arguments in
        if arguments == probe { return modernDiskImageHelp(executable, arguments) }
        return executable == "/usr/sbin/diskutil" ? noAnswer : nil
    }
    let tool = DiskImageTool(runner: runner, now: { 0 })
    try tool.attach(imagePath: "/i.sparsebundle", mountPoint: NSTemporaryDirectory()) { attachedAnyway }
    #expect(runner.commands.filter { $0.hasPrefix("/usr/bin/hdiutil attach") }.count == (attachedAnyway ? 0 : 1))
    #expect(tool.backend == .hdiutil)
}

@Test func anAttachThatMacOSRefusesIsNotTriedAnotherWay() {
    let runner = EngineRunner { executable, arguments in
        if arguments == probe { return modernDiskImageHelp(executable, arguments) }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "image is damaged")
    }
    let error = #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).attach(imagePath: "/i.sparsebundle", mountPoint: NSTemporaryDirectory()) { false }
    }
    #expect(error?.message.contains("image is damaged") == true)
    #expect(!runner.commands.contains { $0.contains("hdiutil") })
}

@Test func theEjectCommandDoesNotNeedTheStorageService() throws {
    let real = DiskExitFactory.matching(SystemCommandRunner())
    #expect(real is ArbitrationDiskExit)
    // Asked without diskutil, so it answers at once.
    let device = try #require(EjectHooks().volume("/System/Volumes/Data")?.device)
    #expect(try real.isConnected(device))
    #expect(try !real.isConnected("disk98765s1"))
}

/// macOS lets only the owner of a folder mount there. For anybody else diskutil opens a window that
/// asks for an admin password.
@Test func aMountPointOfSomebodyElseNeverOpensAPasswordWindow() {
    let runner = EngineRunner { modernDiskImageHelp($0, $1) }
    let error = #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).attach(imagePath: "/i.sparsebundle", mountPoint: "/usr/local") { false }
    }
    #expect(error?.message.contains("/usr/local") == true && error?.exitCode == 78)
    #expect(!runner.commands.contains { $0.contains("attach") })
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aMountPointOnADiskThatIgnoresOwnersNeverOpensAPasswordWindow() throws {
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("offload-owners-\(UUID().uuidString)").path
    let volume = work + "/disk", image = work + "/disk.sparseimage"
    try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: work) }
    func hdiutil(_ arguments: String...) throws {
        let result = try SystemCommandRunner().run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "\(result.stderr)")
    }
    try hdiutil("create", "-quiet", "-size", "50m", "-type", "SPARSE", "-fs", "APFS", "-volname", "OffloadOwners", image)
    try hdiutil("attach", "-quiet", "-nobrowse", "-owners", "off", "-mountpoint", volume, image)
    defer { try? hdiutil("detach", "-quiet", volume) }
    try FileManager.default.createDirectory(atPath: volume + "/m", withIntermediateDirectories: true)
    // The attach itself is a fake: without the check a real one would open the window.
    let runner = EngineRunner { modernDiskImageHelp($0, $1) }
    let error = #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).attach(imagePath: "/i.sparsebundle", mountPoint: volume + "/m") { false }
    }
    #expect(error?.message.contains("ownership") == true)
    #expect(!runner.commands.contains { $0.contains("attach") })
}
