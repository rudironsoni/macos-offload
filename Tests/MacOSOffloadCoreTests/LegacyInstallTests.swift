import Foundation
import Testing
@testable import MacOSOffloadCore

/// launchd with several labels.
private final class Labels: @unchecked Sendable {
    let loaded = LockedBox<Set<String>>([])
    let refuses = LockedBox(false)
    /// The files that launchd names for its jobs.
    let paths = LockedBox<[String: String]>([:])

    func answer(_ executable: String, _ arguments: [String]) -> ProcessResult? {
        guard executable == "/bin/launchctl", let last = arguments.last else { return nil }
        let label = (last as NSString).lastPathComponent.replacingOccurrences(of: ".plist", with: "")
        let missing = ProcessResult(exitCode: 113, stdout: "", stderr: "Could not find service")
        switch arguments.first {
        case "print":
            let path = paths.value[label].map { "\tpath = \($0)\n" } ?? ""
            return loaded.value.contains(label) ? ProcessResult(exitCode: 0, stdout: path + "\tstate = running\n\tpid = 9\n", stderr: "") : missing
        case "bootout":
            guard loaded.value.contains(label) else { return missing }
            loaded.update { $0.remove(label) }
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        case "bootstrap":
            if refuses.value, label.contains("macos-offload") { return ProcessResult(exitCode: 5, stdout: "", stderr: "Bootstrap failed") }
            loaded.update { $0.insert(label) }
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        default: return nil
        }
    }
}

private let offload = "io.github.rudironsoni.xcode-offload.mounts-user"
private let storage = "io.github.rudironsoni.xcode-storage.device-store"

private func file(_ label: String, _ world: ComponentWorld) -> String { "\(world.config.home)/Library/LaunchAgents/\(label).plist" }

private func writeAgent(_ label: String, _ arguments: [String], _ world: ComponentWorld) throws {
    let path = file(label, world)
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let plist: [String: Any] = ["Label": label, "RunAtLoad": true,
        "ProgramArguments": ["/opt/homebrew/bin/xcode-offload"] + arguments + ["--root", world.config.root, "--home", world.config.home]]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
}

/// What 0.3.2 left: its agent, running, and its mounts.json.
private func oldInstall(uuid: String? = nil) throws -> (ComponentWorld, Labels) {
    let labels = Labels()
    let world = try ComponentWorld { labels.answer($0, $1) }
    try writeAgent(offload, ["mounts", "agent"], world)
    labels.loaded.update { $0.insert(offload) }
    let folder = world.config.home + "/Library/Application Support/xcode-offload"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let json = #"{"schemaVersion":1,"rootPath":"\#(world.config.root)","volumeUUID":"\#(uuid ?? "local:" + world.config.root)"}"#
    try json.write(toFile: folder + "/mounts.json", atomically: true, encoding: .utf8)
    return (world, labels)
}

private func repair(_ world: ComponentWorld, load: Bool = true, dryRun: Bool = false) throws -> [String] {
    try world.actions.repair(config: world.config, toolPath: "/tmp/macos-offload", scope: .user, load: load, dryRun: dryRun)
}

@Test func repairTakesOverAnInstallFromBeforeTheRename() throws {
    let (world, labels) = try oldInstall()
    let status = world.check().checks
    #expect(status.contains { $0.status == .warn && $0.label.hasPrefix("Old agent") && $0.detail?.contains("mounts repair --load") == true })
    let plan = try repair(world, dryRun: true)
    #expect(plan.contains { $0.contains(offload) })
    #expect(labels.loaded.value == [offload])

    _ = try repair(world)
    #expect(world.attached == ["devices", "derived-data", "archives"])
    #expect(FileManager.default.fileExists(atPath: world.config.mountConfigurationPath))
    #expect(try StorageTransfer.info(file(offload, world)) == nil)
    #expect(labels.loaded.value == ["io.github.rudironsoni.macos-offload.mounts-user"])
    #expect(!world.check().checks.contains { $0.label.hasPrefix("Old agent") })
    let commands = world.runner.commands
    let stop = try #require(commands.firstIndex { $0.contains("bootout") && $0.contains(offload) })
    let attach = try #require(commands.firstIndex { $0.contains("image attach") })
    #expect(stop < attach)
}

@Test func anOldInstallOfAnotherDiskIsRefusedAndItsAgentStays() throws {
    let (world, labels) = try oldInstall(uuid: "OTHER-DISK")
    #expect(throws: CommandError.self) { try repair(world) }
    #expect(world.attached.isEmpty)
    #expect(labels.loaded.value == [offload])
    #expect(try StorageTransfer.info(file(offload, world)) != nil)
}

@Test func aFailedRepairStartsTheOldAgentAgain() throws {
    let (world, labels) = try oldInstall()
    labels.refuses.update { $0 = true }
    #expect(throws: CommandError.self) { try repair(world) }
    #expect(labels.loaded.value == [offload])
    #expect(try StorageTransfer.info(file(offload, world)) != nil)
}

@Test func uninstallRemovesTheOldInstallForGood() throws {
    let (world, labels) = try oldInstall()
    try writeAgent(storage, ["mount", "devices"], world)
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: false)
    #expect(labels.loaded.value.isEmpty)
    #expect(try StorageTransfer.info(file(offload, world)) == nil && StorageTransfer.info(file(storage, world)) == nil)
    #expect(world.saved() == nil)
}

@Test func onlyAgentFilesOfThisToolAndHomeAreTouched() throws {
    let labels = Labels()
    let world = try ComponentWorld { labels.answer($0, $1) }
    try writeAgent(offload, ["something", "else"], world)
    let other = file(storage, world)
    let plist: [String: Any] = ["Label": storage, "ProgramArguments": ["/x/xcode-storage", "mount", "devices", "--root", "/r", "--home", "/Users/somebody"]]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: other))
    let link = file("io.github.rudironsoni.xcode-offload.device-store", world)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: other)
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try repair(world, load: false)
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: false)
    for path in [file(offload, world), other, link] { #expect(try StorageTransfer.info(path) != nil) }
    #expect(!world.runner.commands.contains { $0.contains("bootout") && $0.contains("xcode-") })
}

@Test func oldSystemFilesAreOnlyNamedWithTheExactCommand() throws {
    let world = try installedWorld()
    let system = try engineTemporaryDirectory()
    let daemon = system + "/Library/LaunchDaemons/io.github.rudironsoni.xcode-offload.caches.plist"
    try FileManager.default.createDirectory(atPath: (daemon as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try "x".write(toFile: daemon, atomically: true, encoding: .utf8)
    let check = try #require(LegacyInstall(config: world.config, system: system).checks().first)
    #expect(check.status == .warn)
    #expect(check.detail?.contains("sudo rm -f \(daemon)") == true && check.detail?.contains("restart") == true)
    #expect(FileManager.default.fileExists(atPath: daemon))
}

// MARK: - what counts as an old install

private func writeOldFile(_ world: ComponentWorld, root: String, uuid: String) throws -> String {
    let path = LegacyInstall.configurationPath(world.config)
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try #"{"schemaVersion":1,"rootPath":"\#(root)","volumeUUID":"\#(uuid)"}"#.write(toFile: path, atomically: true, encoding: .utf8)
    return path
}

private extension ComponentWorld {
    /// This Mac, as the check for an old install sees it.
    func onThisMac<T>(_ work: () throws -> T) rethrows -> T {
        try LegacyInstall.$mac.withValue(LegacyInstall.Mac(runner: runner, state: state), operation: work)
    }
}

@Test func theFileOfARemovedOldInstallDoesNotBlockANewOne() throws {
    let labels = Labels()
    let world = try ComponentWorld { labels.answer($0, $1) }
    let old = try writeOldFile(world, root: "/Volumes/OldDisk/dev", uuid: "11111111-0000-0000-0000-000000000000")
    try world.onThisMac {
        #expect(world.saved() == nil)
        _ = try world.install(ComponentRequest(only: ["archives"]))
        #expect(world.saved()?.rootPath == world.config.root)
    }
    #expect(FileManager.default.fileExists(atPath: old), "ignored, not deleted")
}

@Test func anOldInstallCountsWhileOneOfItsPartsIsLive() throws {
    let labels = Labels()
    let world = try ComponentWorld { labels.answer($0, $1) }
    _ = try writeOldFile(world, root: world.config.root, uuid: "local:" + world.config.root)
    func counts() -> Bool { world.onThisMac { world.saved() != nil } }
    #expect(!counts())

    // A job of this home whose file is gone. The same job of another user is not ours.
    labels.loaded.update { $0.insert(offload) }
    labels.paths.update { $0[offload] = "/Users/somebody/Library/LaunchAgents/\(offload).plist" }
    #expect(!counts())
    labels.paths.update { $0[offload] = file(offload, world) }
    #expect(counts())
    labels.loaded.update { $0.removeAll() }
    #expect(!counts())

    let archives = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    world.state.attach(archives)
    #expect(counts())
    world.state.detach(archives)
    let elsewhere = try ComponentWorld()
    world.state.attach(try #require(Components.mounts(ids: ["archives"], config: elsewhere.config).first))
    #expect(!counts(), "an image of another disk")
}

@Test func whatCannotBeAskedCountsAsLive() throws {
    let world = try ComponentWorld { exe, _ in exe == "/bin/launchctl" ? ProcessResult(exitCode: 1, stdout: "", stderr: "no answer") : nil }
    _ = try writeOldFile(world, root: world.config.root, uuid: "local:" + world.config.root)
    #expect(world.onThisMac { world.saved() != nil })
}

@Test func anOldInstallWithTheDiskAwayIsStillAdopted() throws {
    let (world, _) = try oldInstall()
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".away")
    #expect(world.onThisMac { world.saved()?.rootPath } == world.config.root)
    try world.plugIn()
    _ = try repair(world)
    #expect(world.attached == ["devices", "derived-data", "archives"])
}

@Test func repairStopsAnOldJobWhoseFileIsGone() throws {
    let (world, labels) = try oldInstall()
    labels.paths.update { $0[offload] = file(offload, world) }
    try FileManager.default.removeItem(atPath: file(offload, world))
    _ = try world.onThisMac { try repair(world) }
    #expect(labels.loaded.value == ["io.github.rudironsoni.macos-offload.mounts-user"])
}

/// The loaded job is all that tells which disk the old install used.
@Test func anOldJobWhoseFileIsGoneStillNamesItsDiskAndItsParts() throws {
    func gone(uuid: String? = nil) throws -> (ComponentWorld, Labels) {
        let (world, labels) = try oldInstall(uuid: uuid)
        labels.paths.update { $0[offload] = file(offload, world) }
        try FileManager.default.removeItem(atPath: file(offload, world))
        return (world, labels)
    }
    let (world, _) = try gone()
    _ = try world.onThisMac { try repair(world) }
    #expect(world.attached == ["devices", "derived-data", "archives"])
    #expect(try Components.installedIDs(saved: world.saved()) == ["devices", "derived-data", "archives"])

    // Another disk is refused, also by the second try, when the job no longer runs.
    let works: [(ComponentWorld) throws -> [String]] = [
        { try repair($0) }, { try restoreAll($0) },
        { try $0.actions.uninstall(config: $0.config, scope: .user, unload: true, dryRun: false) }
    ]
    for work in works {
        let (other, _) = try gone(uuid: "OTHER-DISK")
        _ = try? other.onThisMac { try repair(other, dryRun: true) }
        #expect(!FileManager.default.fileExists(atPath: other.config.mountConfigurationPath), "a dry run writes nothing")
        for _ in 0..<2 {
            let error = #expect(throws: CommandError.self) { try other.onThisMac { try work(other) } }
            #expect(error?.message.contains("OTHER-DISK") == true || error?.message.contains("UUID") == true, "\(error?.message ?? "")")
        }
        #expect(other.attached.isEmpty && other.onThisMac { other.saved()?.volumeUUID } == "OTHER-DISK")
    }
}

// MARK: - restore, eject and compact while the old agent runs

private func restoreAll(_ world: ComponentWorld, unload: Bool = true) throws -> [String] {
    try world.actions.restore(config: world.config, unload: unload, dryRun: false, freeBytes: { _ in .max })
}

private func mountOldImages(_ world: ComponentWorld) throws {
    for mount in Components.mounts(ids: Components.classicIDs, config: world.config) {
        try FileManager.default.createDirectory(atPath: mount.mountPoint, withIntermediateDirectories: true)
        world.state.attach(mount)
    }
}

@Test func aFullRestoreRetiresTheOldAgentBeforeItCopies() throws {
    for unload in [true, false] {
        let (world, labels) = try oldInstall()
        try mountOldImages(world)
        _ = try restoreAll(world, unload: unload)
        #expect(labels.loaded.value.isEmpty && world.saved() == nil)
        #expect(try StorageTransfer.info(file(offload, world)) == nil)
        let commands = world.runner.commands
        let stop = try #require(commands.firstIndex { $0.contains("bootout") && $0.contains(offload) })
        let detach = try #require(commands.firstIndex { $0.contains("diskutil eject") })
        #expect(stop < detach)
    }
}

@Test func aFailedRestoreStartsTheOldAgentAgain() throws {
    let (world, labels) = try oldInstall()
    try mountOldImages(world)
    world.failEject = ["archives", "devices", "derived-data"]
    #expect(throws: CommandError.self) { try restoreAll(world) }
    #expect(labels.loaded.value == [offload])
    #expect(try StorageTransfer.info(file(offload, world)) != nil)
}

/// The old agent knows only its own list, and would mount the component again.
@Test func oneComponentCannotLeaveWhileTheOldAgentIsThere() throws {
    let (world, labels) = try oldInstall()
    try mountOldImages(world)
    let tries: [() throws -> [String]] = [
        { try world.actions.restore(config: world.config, only: ["archives"], dryRun: false, freeBytes: { _ in .max }) },
        { try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false) }
    ]
    for work in tries {
        let error = #expect(throws: CommandError.self) { try work() }
        #expect(error?.exitCode == 78 && error?.message.contains("macos-offload mounts repair --load") == true)
    }
    #expect(world.attached == ["devices", "derived-data", "archives"] && labels.loaded.value == [offload])
    // The printed step works.
    _ = try repair(world)
    for work in tries.prefix(1) { _ = try work() }
    #expect(world.attached == ["devices", "derived-data"])
}

@Test func ejectAndCompactKeepTheOldAgentQuietMeanwhile() throws {
    let place = LockedBox("")
    let labels = Labels()
    let world = try ComponentWorld { exe, args in
        if args.starts(with: ["info", "-plist"]) {
            let info: [String: Any] = ["Internal": false, "VolumeUUID": "local:" + place.value, "MountPoint": place.value, "DeviceNode": "/dev/disk987s1"]
            let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            return ProcessResult(exitCode: 0, stdout: String(decoding: data ?? Data(), as: UTF8.self), stderr: "")
        }
        return labels.answer(exe, args)
    }
    place.update { $0 = world.config.root }
    _ = try writeOldFile(world, root: world.config.root, uuid: "local:" + world.config.root)
    try writeAgent(offload, ["mounts", "agent"], world)
    labels.loaded.update { $0.insert(offload) }
    try mountOldImages(world)
    try world.giveImagesASize()
    let works: [() throws -> [String]] = [
        { try world.actions.compact(config: world.config, only: ["archives"], dryRun: false, detach: true) },
        { try world.actions.eject(config: world.config, dryRun: false) }
    ]
    for work in works {
        let before = world.runner.commands.count
        _ = try work()
        let commands = Array(world.runner.commands.dropFirst(before))
        let stop = try #require(commands.firstIndex { $0.contains("bootout") && $0.contains(offload) })
        let detach = try #require(commands.firstIndex { $0.contains("diskutil eject") })
        let start = try #require(commands.lastIndex { $0.contains("bootstrap") && $0.contains(offload) })
        let last = try #require(commands.lastIndex { $0.contains("diskutil eject") || $0.contains("image attach") })
        #expect(stop < detach && last < start)
        #expect(labels.loaded.value == [offload])
    }
}

/// Ctrl-C or a kill in the middle of a compact, an eject or a restore: nothing starts the agent.
@Test func recoverStartsTheOldAgentThatAStoppedCommandLeftOff() throws {
    let (world, labels) = try oldInstall()
    let recover = { (dryRun: Bool) in try world.actions.recover(config: world.config, dryRun: dryRun) }
    // Nothing is wrong yet.
    #expect(throws: CommandError.self) { try recover(false) }
    labels.loaded.update { $0.removeAll() }
    let check = try #require(world.onThisMac { world.check().checks.first { $0.label.hasPrefix("Old agent") } })
    #expect(check.detail?.contains("macos-offload mounts recover") == true, "\(check.humanLine)")
    #expect(try recover(true).contains { $0.contains(offload) } && labels.loaded.value.isEmpty)
    #expect(try recover(false).contains { $0.contains(offload) })
    #expect(labels.loaded.value == [offload])
    #expect(world.onThisMac { world.check().checks.first { $0.label.hasPrefix("Old agent") }?.detail?.contains("mounts recover") } == false)

    // An interrupted full restore leaves a journal as well.
    let id = "archives"
    let journal = try MountOperation(kind: .restore, config: world.config, uuid: "local:" + world.config.root, previous: world.saved(),
                                     mounts: Components.mounts(ids: [id], config: world.config), table: world.state.mounts(), components: [id])
    try journal.save(world.config)
    labels.loaded.update { $0.removeAll() }
    _ = try recover(false)
    #expect(labels.loaded.value == [offload])
    #expect(try StorageTransfer.info(MountOperation.path(world.config)) == nil)
}

@Test func recoverLeavesTheOldAgentOffNextToTheNewOne() throws {
    let (world, labels) = try oldInstall()
    labels.loaded.update { $0.removeAll() }
    try FileManager.default.createDirectory(atPath: world.config.home + "/Library/LaunchAgents", withIntermediateDirectories: true)
    try "new".write(toFile: world.config.mountUserLaunchAgentPath, atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
    #expect(labels.loaded.value.isEmpty)
}
