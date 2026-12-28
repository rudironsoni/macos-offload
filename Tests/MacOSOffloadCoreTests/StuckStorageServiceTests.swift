import Foundation
import Testing
@testable import MacOSOffloadCore

// Seen on macOS 27.3: storagekitd stops answering. `diskutil list`, `image` and `eject` then wait
// forever, while hdiutil, `diskutil info` and Disk Arbitration still work.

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
    try tool.attach(imagePath: "/i.sparsebundle", mountPoint: "/m") { attachedAnyway }
    #expect(runner.commands.filter { $0.hasPrefix("/usr/bin/hdiutil attach") }.count == (attachedAnyway ? 0 : 1))
    #expect(tool.backend == .hdiutil)
}

@Test func anAttachThatMacOSRefusesIsNotTriedAnotherWay() {
    let runner = EngineRunner { executable, arguments in
        if arguments == probe { return modernDiskImageHelp(executable, arguments) }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "image is damaged")
    }
    let error = #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).attach(imagePath: "/i.sparsebundle", mountPoint: "/m") { false }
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
