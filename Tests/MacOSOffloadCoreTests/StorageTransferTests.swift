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
    let context = MountAgentContext(actions: actions, config: config, effectiveRoot: EffectiveRootCache(), flusher: MountFlusher(),
                                    sleepLimit: 60) // Parallel disk tests can be slow.
    let acknowledged = DispatchSemaphore(value: 0)
    context.powerEvent(0xe0000280) { acknowledged.signal() }
    #expect(acknowledged.wait(timeout: .now() + 65) == .success)
    #expect(try actions.state.attachments().attachments(of: mount.imagePath).isEmpty)
    #expect(try enginePermissions(mount.mountPoint) == 0o555)
    #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.state == .sleeping)
    context.trigger() // Disk Arbitration reports the agent's own detach.
    context.powerEvent(0xe0000300) { Issue.record("unexpected power acknowledgement") }
    let deadline = Date().addingTimeInterval(60)
    while MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.state != .ready && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.1)
    }
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "survives sleep")
    let report = try #require(MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.lastSleep)
    #expect(report.components[mount.id] == "flushed and detached")
    #expect(report.wake?.contains("1 reattached") == true)

    // A real open writer should veto a normal detach. The second wake must
    // verify the surviving attachment and leave the descriptor usable.
    let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: marker))
    defer { try? writer.close() }
    context.powerEvent(0xe0000280, token: 2) { acknowledged.signal() }
    #expect(acknowledged.wait(timeout: .now() + 65) == .success)
    #expect(try actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.lastError?.contains(mount.id) == true)
    context.powerEvent(0xe0000300) {}
    let secondDeadline = Date().addingTimeInterval(60)
    while MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.state != .ready && Date() < secondDeadline {
        Thread.sleep(forTimeInterval: 0.1)
    }
    #expect(MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.lastSleep?.wake?.contains("1 existing verified") == true)
    try writer.seekToEnd()
    try writer.write(contentsOf: Data(" twice".utf8))
    try writer.close()
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "survives sleep twice")
    _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
}

@Test func phase61SleepRequestRequiresVerifiedEjection() throws {
    for mode in ["success", "busy", "still-present", "store-present", "inventory-failed", "build", "device", "preview", "sleep-failed"] {
        let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        let uuid = "local:" + config.root
        let saved = MountConfiguration(rootPath: config.root, volumeUUID: uuid, components: ["archives"])
        try MountLifecycleFiles.write(configuration: saved, config: config, fileManager: .default)
        let info = try PropertyListSerialization.data(fromPropertyList: ["Internal": false, "VolumeUUID": uuid,
            "MountPoint": config.root, "DeviceNode": "/dev/disk987s1",
            "APFSPhysicalStores": [["APFSPhysicalStore": "disk985s2"]]] as [String: Any], format: .xml, options: 0)
        let devices = mode == "still-present" ? ["disk0", "disk987s1"] : mode == "store-present" ? ["disk0", "disk985", "disk985s2"] : ["disk0"]
        let inventory = try PropertyListSerialization.data(fromPropertyList: ["AllDisks": devices], format: .xml, options: 0)
        let runner = EngineRunner { exe, args in
            if args.starts(with: ["info", "-plist"]) { return ProcessResult(exitCode: 0, stdout: String(decoding: info, as: UTF8.self), stderr: "") }
            if exe == "/bin/ps", mode == "device" { return ProcessResult(exitCode: 0, stdout: "\(getuid()) 202 /usr/bin/devicectl", stderr: "") }
            if exe == "/usr/bin/pmset", mode == "sleep-failed" { return ProcessResult(exitCode: 1, stdout: "", stderr: "denied") }
            if exe == "/bin/ps", mode == "build" { return ProcessResult(exitCode: 0, stdout: "\(getuid()) 201 /usr/bin/xcodebuild", stderr: "") }
            if args.first == "eject", mode == "busy" { return ProcessResult(exitCode: 1, stdout: "", stderr: "busy") }
            if args == ["list", "-plist"] { return ProcessResult(exitCode: mode == "inventory-failed" ? 1 : 0, stdout: String(decoding: inventory, as: UTF8.self), stderr: "") }
            return nil
        }
        let actions = MountActions(runner: runner, state: FakeMountState())
        if mode == "success" || mode == "preview" {
            let plan = try actions.eject(config: config, dryRun: mode == "preview", sleep: true)
            #expect(plan.joined().lowercased().contains("sleep"))
        } else {
            #expect(throws: CommandError.self) { try actions.eject(config: config, dryRun: false, sleep: true) }
        }
        #expect(runner.commands.filter { $0 == "/usr/bin/pmset sleepnow" }.count == (["success", "sleep-failed"].contains(mode) ? 1 : 0))
        if mode == "success" {
            #expect(runner.commands.last == "/usr/bin/pmset sleepnow")
            // macOS now delivers WillSleep. The SSD is already gone.
            try FileManager.default.moveItem(atPath: config.root, toPath: config.root + ".ejected")
            let agent = AgentLifecycle(config: config, actions: actions,
                                       flusher: MountFlusher(state: FakeMountState(), syncer: RecordingSyncer()))
            #expect(throws: CommandError.self) { try agent.reconcile() } // Disk Arbitration arrives first.
            try agent.sleep()
            let snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)
            #expect(snapshot?.lastSleep?.summary.contains("ejection verified") == true)
            #expect(snapshot?.lastError == nil)
        }
        if mode == "build" || mode == "preview" {
            #expect(!runner.commands.contains { $0.contains("eject") || $0.contains("/bin/kill") })
        }
    }
}

@Test func phaseEightVMsBlockEjectBeforeStoppingTools() throws {
    for (id,name) in [("docker","com.docker.backend"),("orbstack","OrbStack Helper"),("colima","limactl"),("android-avd","qemu-system-aarch64")] {
        let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        let uuid = "local:" + c.root
        try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: uuid, components: [id]),
                                      config: c, fileManager: .default)
        let info = try PropertyListSerialization.data(fromPropertyList: ["Internal": false, "VolumeUUID": uuid,
            "MountPoint": c.root, "DeviceNode": "/dev/disk987s1"] as [String: Any], format: .xml, options: 0)
        let runner = EngineRunner { exe, args in
            if args.starts(with: ["info","-plist"]) { return ProcessResult(exitCode: 0, stdout: String(decoding: info, as: UTF8.self), stderr: "") }
            if exe == "/bin/ps" { return ProcessResult(exitCode: 0, stdout: "\(getuid()) 222 /Applications/\(name)", stderr: "") }
            return nil
        }
        let actions = MountActions(runner: runner, state: FakeMountState())
        let failure = #expect(throws: CommandError.self) { try actions.eject(config: c, dryRun: false) }
        #expect(failure?.exitCode == 75 && failure?.message.contains(name) == true)
        #expect(!runner.commands.contains { $0.contains("kill") || $0.contains("diskutil eject") })
    }
}

/// macOS refuses to move a folder that its owner cannot write: to another parent everywhere, and
/// on macOS 15 also within one parent.
@Test(arguments: [0o555, 0o500, 0o755], [false, true])
func aReadOnlyFolderMovesAndKeepsItsMode(_ mode: Int, sameParent: Bool) throws {
    let parent = try engineTemporaryDirectory()
    let source = parent + "/source"
    let target = try (sameParent ? parent : engineTemporaryDirectory()) + "/target"
    let fm = FileManager.default
    try fm.createDirectory(atPath: source, withIntermediateDirectories: false)
    try "kept".write(toFile: source + "/file", atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: source)
    defer { for path in [source, target] { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) } }
    try StorageTransfer.renameExclusive(source, target)
    #expect(try StorageTransfer.info(source) == nil)
    #expect(try Int(StorageTransfer.info(target)!.st_mode & 0o777) == mode)
    #expect(try String(contentsOfFile: target + "/file", encoding: .utf8) == "kept")
}

@Test func aReadOnlyFolderThatCannotMoveKeepsItsMode() throws {
    let source = try engineTemporaryDirectory()
    let target = try engineTemporaryDirectory()
    let fm = FileManager.default
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: source)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source) }
    #expect(throws: CommandError.self) { try StorageTransfer.renameExclusive(source, target) }
    #expect(try StorageTransfer.info(source)!.st_mode & 0o777 == 0o555)
}
