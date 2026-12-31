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
            try MountActions(runner: runner).install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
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
    let origin = "0081;65000000;Safari;11111111-1111-1111-1111-111111111111"
    #expect(setxattr(marker, "com.apple.quarantine", origin, origin.utf8.count, 0, 0) == 0)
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
    #expect(try leftovers(mount).isEmpty)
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
    // The image still holds "changed". No backup holds that, so migration must not replace it.
    try "edited".write(toFile: marker, atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) {
        try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: request, localData: .migrate)
    }
    #expect(try actions.state.mounts().entry(at: path) == nil)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "edited")
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(config)))
    // With the same files on the Mac, the new backup holds all of the image.
    try "changed".write(toFile: marker, atomically: true, encoding: .utf8)
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: request, localData: .migrate)
    #expect(try actions.state.mounts().entry(at: path) != nil)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "changed")
    #expect(try String(contentsOfFile: backup, encoding: .utf8) == "original")
    _ = try actions.restore(config: config, dryRun: false)
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "changed")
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
        var actions = MountActions(runner: runner, state: FakeMountState())
        actions.ejectPatience = 0
        actions.systemPatience = 0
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
        let settings = ["docker": ("Library/Group Containers/group.com.docker/settings-store.json", "DataFolder"), "orbstack": (".orbstack/vmconfig.json", "data_dir")]
        if let (file, key) = settings[id] {
            let path = c.home + "/" + file
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(#"{"\#(key)":"\#(c.root)/VM"}"#.utf8).write(to: URL(fileURLWithPath: path))
        }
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

/// The first move and the retry both fail, because the parent refuses them.
@Test func aReadOnlyFolderThatCannotMoveKeepsItsMode() throws {
    let parent = try engineTemporaryDirectory()
    let source = parent + "/source"
    let target = try engineTemporaryDirectory() + "/target"
    let fm = FileManager.default
    try fm.createDirectory(atPath: source, withIntermediateDirectories: false)
    for path in [source, parent] { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path) }
    defer { for path in [parent, source] { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) } }
    #expect(throws: CommandError.self) { try StorageTransfer.renameExclusive(source, target) }
    #expect(try StorageTransfer.info(source)!.st_mode & 0o777 == 0o555)
}

@Test func copiesKeepExtendedAttributesAccessListsAndLinkedFiles() throws {
    let source = try engineTemporaryDirectory()
    let copy = try engineTemporaryDirectory()
    let file = source + "/file"
    try "data".write(toFile: file, atomically: true, encoding: .utf8)
    try FileManager.default.linkItem(atPath: file, toPath: source + "/second")
    #expect(setxattr(file, "lab.note", "kept", 4, 0, 0) == 0)
    let runner = SystemCommandRunner()
    #expect(try runner.run("/bin/chmod", arguments: ["+a", "everyone deny delete", file], environment: [:]).succeeded)
    defer { _ = try? runner.run("/bin/chmod", arguments: ["-R", "-N", source, copy], environment: [:]) }
    try StorageTransfer.copy(source, to: copy)
    #expect(getxattr(copy + "/file", "lab.note", nil, 0, 0, 0) == 4)
    #expect(try runner.run("/bin/ls", arguments: ["-le", copy], environment: [:]).stdout.contains("deny delete"))
    #expect(try String(contentsOfFile: copy + "/second", encoding: .utf8) == "data")
}

// MARK: - removing the local copy after a migration

private func makeStubbornTree(_ path: String, outside: String) throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: path + "/locked/inner", withIntermediateDirectories: true)
    try "x".write(toFile: path + "/locked/inner/file", atomically: true, encoding: .utf8)
    try "y".write(toFile: path + "/locked/fixed", atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: path + "/link", withDestinationPath: outside)
    #expect(chflags(path + "/locked/fixed", UInt32(UF_IMMUTABLE)) == 0)
    for folder in ["/locked/inner", "/locked"] {
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path + folder)
    }
}

@Test func removingATreeHandlesLockedItemsAndNeverFollowsLinks() throws {
    let outside = try engineTemporaryDirectory()
    try "kept".write(toFile: outside + "/file", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outside)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside) }
    let tree = try engineTemporaryDirectory() + "/tree"
    try makeStubbornTree(tree, outside: outside)
    try StorageTransfer.removeTree(tree)
    #expect(try StorageTransfer.info(tree) == nil)
    #expect(try StorageTransfer.info(outside)!.st_mode & 0o777 == 0o555)
    #expect(try String(contentsOfFile: outside + "/file", encoding: .utf8) == "kept")
}

private func leftovers(_ mount: ManagedMount) throws -> [String] {
    let folder = (mount.mountPoint as NSString).deletingLastPathComponent
    return try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.contains(".offload-") }
}

@Test func aMigrationWithAReadOnlySubfolderFreesTheLocalDisk() throws {
    let world = try ComponentWorld()
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    let inner = mount.mountPoint + "/sub"
    try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: true)
    try "data".write(toFile: inner + "/file", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: inner)
    _ = try world.install(ComponentRequest(only: ["archives"]), localData: .backupOnly)
    #expect(try leftovers(mount).isEmpty)
}

@Test(arguments: [false, true])
func repairRemovesOnlyALeftoverThatTheBackupHolds(extraFile: Bool) throws {
    let world = try ComponentWorld()
    let request = ComponentRequest(only: ["archives"])
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    _ = try world.install(request)
    let token = UUID().uuidString
    let stage = mount.mountPoint + ".offload-" + token
    let backup = world.config.mountUserBackupRoot + "/" + token + "/archives"
    for folder in [stage, backup] {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try "data".write(toFile: folder + "/file", atomically: true, encoding: .utf8)
    }
    // The earlier removal had already deleted this one.
    try "gone".write(toFile: backup + "/deleted", atomically: true, encoding: .utf8)
    if extraFile { try "new".write(toFile: stage + "/unknown", atomically: true, encoding: .utf8) }
    let warning = world.status().checks.first { $0.status == .warn && $0.detail?.contains(stage) == true }
    #expect(warning?.detail?.contains("mounts repair") == true)
    _ = try world.install(dryRun: true)
    #expect(try leftovers(mount).count == 1)
    let actions = try world.install()
    #expect(try leftovers(mount).isEmpty != extraFile)
    #expect(actions.contains { $0.contains(stage) && $0.contains("Warning") } == extraFile)
    #expect(FileManager.default.fileExists(atPath: backup + "/file"))
    #expect(!world.status().checks.contains { $0.detail?.contains(stage) == true } != extraFile)
}

// MARK: - a second try after an interrupted migration

@Test func onlyAPartialCopyIsContainedInTheOriginal() throws {
    let original = try engineTemporaryDirectory()
    let copy = try engineTemporaryDirectory()
    func write(_ text: String, _ path: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }
    try write("complete", original + "/a")
    try write("another", original + "/b")
    #expect(try StorageTransfer.isContained(copy, in: original))
    try write("comp", copy + "/a")
    #expect(try !StorageTransfer.isContained(copy, in: original))
    #expect(try StorageTransfer.isContained(copy, in: original, unfinished: true))
    for other in ["cOmp", "complete and more"] {
        try write(other, copy + "/a")
        #expect(try !StorageTransfer.isContained(copy, in: original, unfinished: true))
    }
    try write("complete", copy + "/a")
    try write("mine", copy + "/c")
    #expect(try !StorageTransfer.isContained(copy, in: original, unfinished: true))
}

/// The pretend image shows its files at the mount point once it is attached.
private func worldWithImageFiles(_ files: [String: String]) throws -> (ComponentWorld, ManagedMount) {
    let point = LockedBox("")
    let world = try ComponentWorld { executable, arguments in
        guard executable == "/usr/sbin/diskutil" else { return nil }
        if arguments.first == "eject" {
            for name in files.keys { try? FileManager.default.removeItem(atPath: point.value + "/" + name) }
        }
        guard arguments.starts(with: ["image", "attach", "--mountPoint"]) else { return nil }
        for (name, text) in files {
            chmod(point.value, 0o755)
            try? text.write(toFile: point.value + "/" + name, atomically: true, encoding: .utf8)
        }
        return nil
    }
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    point.update { $0 = mount.mountPoint }
    try FileManager.default.createDirectory(atPath: mount.mountPoint, withIntermediateDirectories: true)
    try "complete".write(toFile: mount.mountPoint + "/a", atomically: true, encoding: .utf8)
    return (world, mount)
}

@Test func migrationReplacesItsOwnUnfinishedCopy() throws {
    let (world, mount) = try worldWithImageFiles(["a": "comp"])
    let actions = try world.install(ComponentRequest(only: ["archives"]), localData: .migrate)
    #expect(try String(contentsOfFile: mount.mountPoint + "/a", encoding: .utf8) == "complete")
    #expect(actions.contains { $0.contains("Replaced the copy") })
}

@Test func migrationNeverReplacesOtherFilesInTheImage() throws {
    let (world, mount) = try worldWithImageFiles(["mine": "only here"])
    let failure = #expect(throws: CommandError.self) {
        try world.install(ComponentRequest(only: ["archives"]), localData: .migrate)
    }
    #expect(try String(contentsOfFile: mount.mountPoint + "/a", encoding: .utf8) == "complete")
    #expect(failure?.message.contains("--backup-only") == true)
    #expect(failure?.message.contains(world.config.mountUserBackupRoot) == true)
}

/// An uninstall keeps the image. Its files are the ones in use, even if an old backup has them.
@Test func migrationNeverReplacesAnImageThatOnlyAnOlderBackupHolds() throws {
    let (world, mount) = try worldWithImageFiles(["old": "in use"])
    let older = world.config.mountUserBackupRoot + "/" + UUID().uuidString + "/archives"
    try FileManager.default.createDirectory(atPath: older, withIntermediateDirectories: true)
    try "in use".write(toFile: older + "/old", atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives"]), localData: .migrate) }
    #expect(try String(contentsOfFile: mount.mountPoint + "/a", encoding: .utf8) == "complete")
}

@Test func aCopyWithItsOwnExtendedAttributesIsNotContained() throws {
    let original = try engineTemporaryDirectory(), copy = try engineTemporaryDirectory()
    for folder in [original, copy] { try "data".write(toFile: folder + "/a", atomically: true, encoding: .utf8) }
    func note(_ folder: String, _ name: String, _ value: String) { #expect(setxattr(folder + "/a", name, value, value.utf8.count, 0, 0) == 0) }
    note(original, "user.extra", "1")
    #expect(try StorageTransfer.isContained(copy, in: original))
    note(copy, "user.note", "1")
    #expect(try !StorageTransfer.isContained(copy, in: original))
    note(original, "user.note", "2")
    #expect(try !StorageTransfer.isContained(copy, in: original))
    note(original, "user.note", "1")
    #expect(try StorageTransfer.isContained(copy, in: original))
    // Every copy to another volume gets a new value.
    note(original, "com.apple.quarantine", "0081;65000000;Safari;")
    note(copy, "com.apple.quarantine", "0081;6b314fc4;;")
    #expect(try StorageTransfer.isContained(copy, in: original))
    // A stopped copy can hold the start of a resource fork.
    note(original, "com.apple.ResourceFork", "complete")
    note(copy, "com.apple.ResourceFork", "comp")
    #expect(try !StorageTransfer.isContained(copy, in: original))
    #expect(try StorageTransfer.isContained(copy, in: original, unfinished: true))
}

@Test func removingATreeKeepsTheLocksOfAFileLinkedElsewhere() throws {
    let base = try engineTemporaryDirectory(), outside = base + "/kept"
    try FileManager.default.createDirectory(atPath: base + "/tree", withIntermediateDirectories: true)
    try "data".write(toFile: outside, atomically: true, encoding: .utf8)
    #expect(link(outside, base + "/tree/file") == 0)
    let access = Process()
    access.executableURL = URL(fileURLWithPath: "/bin/chmod")
    access.arguments = ["+a", "everyone deny write", outside]
    try access.run()
    access.waitUntilExit()
    #expect(chflags(outside, UInt32(UF_IMMUTABLE)) == 0)
    defer { chflags(outside, 0) }
    try StorageTransfer.removeTree(base + "/tree")
    #expect(try StorageTransfer.info(base + "/tree") == nil)
    #expect(try StorageTransfer.info(outside)!.st_flags & UInt32(UF_IMMUTABLE) != 0)
    let list = acl_get_link_np(outside, ACL_TYPE_EXTENDED)
    #expect(list != nil)
    if let list { acl_free(UnsafeMutableRawPointer(list)) }
}
