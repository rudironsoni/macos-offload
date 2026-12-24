import Foundation
import Testing
@testable import MacOSOffloadCore

@Test func phaseFiveCopiesHiddenFilesAndLinksAndDetectsDamage() throws {
    let source = try engineTemporaryDirectory()
    let destination = try engineTemporaryDirectory()
    let fm = FileManager.default
    try fm.createDirectory(atPath: source + "/.hidden/empty", withIntermediateDirectories: true)
    try "abc".write(toFile: source + "/.hidden/item", atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: source + "/link", withDestinationPath: "../missing")
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination)
    try StorageTransfer.copy(source, to: destination)
    #expect(try StorageTransfer.info(destination)!.st_mode & 0o777 == 0o700)
    try StorageTransfer.verify(source, destination)
    #expect(try fm.destinationOfSymbolicLink(atPath: destination + "/link") == "../missing")
    #expect(throws: CommandError.self) { try StorageTransfer.copy(source, to: destination) }
    try "xyz".write(toFile: destination + "/.hidden/item", atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) { try StorageTransfer.verify(source, destination) }
}

@Test func phaseFivePreflightRejectsActiveToolsAndInsufficientSpace() throws {
    for name in ["Xcode", "Simulator", "launchd_sim"] {
        let runner = EngineRunner { _, _ in ProcessResult(exitCode: 0, stdout: "\(getuid()) 123 /Applications/\(name)\n", stderr: "") }
        #expect(throws: CommandError.self) { try StorageTransfer.requireIdle(runner) }
    }
    #expect(throws: CommandError.self) { try StorageTransfer.checkSpace(needed: 200, available: 100, path: "/test") }
    #expect(throws: CommandError.self) { try StorageTransfer.checkFilesystem("exfat") }
    try StorageTransfer.checkFilesystem("apfs")
}

@Test func phaseFiveEjectWaitsForSimulatorShutdownAndOnlyStopsOwnedTools() throws {
    let folder = try engineTemporaryDirectory()
    let config = StorageConfig(root: folder, home: try engineTemporaryDirectory())
    let count = LockedBox(0)
    let terminated = LockedBox(false)
    let runner = EngineRunner { exe, args in
        if exe == "/usr/bin/xcrun", args.contains("list") {
            count.update { $0 += 1 }
            let state = count.value == 1 ? "Booted" : count.value == 2 ? "Shutting Down" : "Shutdown"
            return ProcessResult(exitCode: 0, stdout: #"{"devices":{"iOS":[{"udid":"A","state":"\#(state)"}]}}"#, stderr: "")
        }
        if exe == "/bin/ps" {
            var lines = "\(getuid()) 222 \(folder)-other/bin/tool\n0 333 \(folder)/bin/other\n"
            if !terminated.value { lines += "\(getuid()) 444 \(folder)/bin/tool\n" }
            return ProcessResult(exitCode: 0, stdout: lines, stderr: "")
        }
        if exe == "/bin/kill" { terminated.update { $0 = true } }
        return nil
    }
    try EjectPreparation(runner: runner).stopSimulators(at: config.deviceMount)
    try EjectPreparation(runner: runner).stopTools(in: folder)
    #expect(count.value >= 3)
    #expect(runner.commands.contains { $0.contains("--set \(config.deviceMount) shutdown A") })
    #expect(runner.commands.filter { $0.contains("/bin/kill") } == ["/bin/kill -TERM 444"])
}

@Test func phaseFiveMacOSNobodyAccountDoesNotBlockPreflight() throws {
    let runner = EngineRunner { _, _ in ProcessResult(exitCode: 0, stdout: "-2 876 /usr/libexec/background\n", stderr: "") }
    try StorageTransfer.requireIdle(runner)
}

@Test func phaseFiveUnexpectedSimulatorStateBlocksTheMove() throws {
    let world = try engineTemporaryDirectory()
    let config = StorageConfig(root: world + "/disk", home: world + "/home")
    for path in [config.root, config.deviceMount, config.mountArchivesMount] {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    try "fixture".write(toFile: config.deviceMount + "/device_set.plist", atomically: true, encoding: .utf8)
    try "keep".write(toFile: config.mountArchivesMount + "/file", atomically: true, encoding: .utf8)
    for response in [#"{"devices":{"iOS":[{"udid":"A","state":"Booted"}]}}"#, "unknown"] {
        let runner = EngineRunner { exe, _ in
            exe == "/usr/bin/xcrun" ? ProcessResult(exitCode: 0, stdout: response, stderr: "") : nil
        }
        #expect(throws: (any Error).self) {
            try MountActions(runner: runner).install(config: config, toolPath: "/tmp/tool", scope: .user, load: false,
                dryRun: true, components: ComponentRequest(only: ["archives"]), localData: .migrate)
        }
        #expect(!runner.commands.contains { $0.contains("shutdown") })
    }
}

@Test func phaseFiveSimulatorShutdownTimeoutStopsEject() throws {
    let runner = EngineRunner { _, _ in
        ProcessResult(exitCode: 0, stdout: #"{"devices":{"iOS":[{"udid":"A","state":"Shutting Down"}]}}"#, stderr: "")
    }
    #expect(throws: CommandError.self) { try EjectPreparation(runner: runner, timeout: 0).stopSimulators(at: "/tmp/lab") }
    #expect(!runner.commands.contains { $0.contains("shutdown A") })
}

@Test func phaseFivePreflightRechecksShortLivedBuildTools() throws {
    let count = LockedBox(0)
    let runner = EngineRunner { _, _ in
        count.update { $0 += 1 }
        let name = count.value == 1 ? "xcodebuild" : "test"
        return ProcessResult(exitCode: 0, stdout: "\(getuid()) 133 /bin/\(name)\n", stderr: "")
    }
    try StorageTransfer.requireIdle(runner)
    #expect(count.value >= 2)
}

/// Uses one real APFS sparsebundle, a fresh root and a fresh home. Never load the agent.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func phaseFiveRealImagePreservesBothVersionsAcrossRestore() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: config).first)
    let path = mount.mountPoint
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    let marker = path + "/.marker"
    try "original".write(toFile: marker, atomically: true, encoding: .utf8)
    defer {
        // Detach only this test's verified image if an assertion or operation failed.
        if (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: path)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    let request = ComponentRequest(only: [mount.id])
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: request, localData: .migrate)
    try #require(actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: path))
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "original")
    try "changed".write(toFile: marker, atomically: true, encoding: .utf8)
    _ = try actions.restore(config: config, dryRun: true)
    #expect(try actions.state.mounts().entry(at: path) != nil)
    _ = try actions.restore(config: config, dryRun: false)
    #expect(try actions.state.mounts().entry(at: path) == nil)
    #expect(try actions.state.attachments().attachments(of: mount.imagePath).isEmpty)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "changed")
    let token = try #require(FileManager.default.contentsOfDirectory(atPath: config.mountUserBackupRoot).first)
    let backup = "\(config.mountUserBackupRoot)/\(token)/\(mount.id)/.marker"
    #expect(try String(contentsOfFile: backup, encoding: .utf8) == "original")
    #expect(throws: CommandError.self) {
        try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: request, localData: .migrate)
    }
    #expect(try actions.state.mounts().entry(at: path) == nil)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "changed")
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(config)))
}

/// Deliver the power messages to the production handler without sleeping the host.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func phaseSixRealImageDetachesForSleepAndReattachesOnWake() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: config).first)
    let marker = mount.mountPoint + "/sleep-marker"
    defer {
        if (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: ComponentRequest(only: [mount.id]))
    try "survives sleep".write(toFile: marker, atomically: true, encoding: .utf8)
    let context = MountAgentContext(actions: actions, config: config, effectiveRoot: EffectiveRootCache(), flusher: MountFlusher())
    var acknowledged = false
    context.powerEvent(0xe0000280) { acknowledged = true }
    #expect(acknowledged)
    #expect(try actions.state.attachments().attachments(of: mount.imagePath).isEmpty)
    #expect(try enginePermissions(mount.mountPoint) == 0o555)
    #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.state == .sleeping)
    context.trigger() // Disk Arbitration reports the agent's own detach.
    context.powerEvent(0xe0000300) { Issue.record("unexpected power acknowledgement") }
    let deadline = Date().addingTimeInterval(30)
    while MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.state != .ready && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.1)
    }
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "survives sleep")
    _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
}
