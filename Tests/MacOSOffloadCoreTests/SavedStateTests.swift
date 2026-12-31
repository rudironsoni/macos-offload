import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

/// An install of two components whose list is gone.
private func worldWithoutItsList(agent: Bool = true) throws -> ComponentWorld {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    try FileManager.default.removeItem(atPath: world.config.mountConfigurationPath)
    if !agent { try FileManager.default.removeItem(atPath: world.config.mountUserLaunchAgentPath) }
    return world
}

private func namesBoth(_ text: String?) -> Bool {
    text?.contains("saved state missing") == true && text?.contains("archives") == true && text?.contains("previews") == true
}

@Test(arguments: [true, false]) func uninstallWithoutTheListRemovesNothing(agent: Bool) throws {
    let world = try worldWithoutItsList(agent: agent)
    let before = world.runner.commands
    let file = world.config.mountUserLaunchAgentPath
    for dryRun in [true, false] {
        let error = #expect(throws: CommandError.self) {
            try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: dryRun)
        }
        #expect(error?.exitCode == 78 && namesBoth(error?.message))
    }
    let one = #expect(throws: CommandError.self) {
        try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
    }
    #expect(one?.exitCode == 78 && namesBoth(one?.message))
    #expect(world.attached == ["archives", "previews"])
    #expect(FileManager.default.fileExists(atPath: file) == agent)
    #expect(FileManager.default.fileExists(atPath: world.config.mountStatePath))
    #expect(!world.runner.commands.dropFirst(before.count).contains { $0.contains(" eject ") || $0.contains("bootout") })
}

@Test func statusAndDoctorNameTheImagesWithoutTheList() throws {
    let world = try worldWithoutItsList()
    let status = world.status()
    #expect(!status.passed && status.exitCode == 1)
    #expect(status.checks.contains { $0.status == .fail && namesBoth($0.humanLine.lowercased()) })
    #expect(MountStatusFormatter.messages(for: status).contains { namesBoth($0.lowercased()) })
    let doctor = Doctor(runner: world.runner, actions: world.actions).run(config: world.config, requireShims: false, validateSimctl: false)
    #expect(!doctor.passed && doctor.checks.contains { $0.status == .fail && namesBoth($0.humanLine.lowercased()) })
    let refused = #expect(throws: CommandError.self) { try world.actions.reconcile(config: world.config, dryRun: false) }
    #expect(namesBoth(refused?.message))
    #expect(!FileManager.default.fileExists(atPath: world.config.mountConfigurationPath))

    // The advice that they give works.
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    #expect(world.saved()?.components == ["archives", "previews"])
    #expect(!world.status().checks.contains { $0.label == MissingSavedState.label })
}

/// A shorter list would make everybody forget the rest, which is still attached.
@Test(arguments: [true, false]) func aShorterListIsRefusedWhileMoreIsAttached(dryRun: Bool) throws {
    let world = try worldWithoutItsList()
    for request in [ComponentRequest(only: ["archives"]), ComponentRequest(only: ["derived-data"])] {
        let error = #expect(throws: CommandError.self) { try world.install(request, dryRun: dryRun) }
        #expect(error?.exitCode == 78 && namesBoth(error?.message))
        #expect(world.saved() == nil)
        #expect(world.attached == ["archives", "previews"])
    }
    // More than what is attached is fine.
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "derived-data"]))
    #expect(world.saved()?.components == ["derived-data", "archives", "previews"])
}

/// repair refuses some components without this word, so the advice needs it.
@Test func theAdviceWorksForComponentsThatNeedTheYoloProfile() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", "runtimes"]))
    try FileManager.default.removeItem(atPath: world.config.mountConfigurationPath)
    let missing = try #require(try world.actions.missingSavedState(world.config))
    #expect(missing.detail.contains("mounts repair --load --profile yolo --only runtimes,archives --root"))
}

/// Both homes use the same SSD, so the images have the same paths.
@Test func theImagesOfAnotherHomeAreNotOurs() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let other = StorageConfig(root: world.config.root, home: try engineTemporaryDirectory())
    #expect(try world.actions.missingSavedState(other) == nil)
    #expect(!world.actions.status(config: other, scope: .user).checks.contains { $0.label == MissingSavedState.label })
    _ = try world.actions.uninstall(config: other, scope: .user, unload: false, dryRun: false)

    // Nor while one of them is attached without its volume, as in a check.
    let archives = Components.mounts(ids: ["archives"], config: world.config)[0]
    world.state.keepOnlyTheImage(archives)
    #expect(try world.actions.missingSavedState(other) == nil)
    _ = try world.actions.uninstall(config: other, scope: .user, unload: false, dryRun: false)
    #expect(try world.state.attachments().count == 2)
    #expect(world.saved()?.components == ["archives", "previews"])

    // The home that it belongs to still names it when its list is lost.
    try FileManager.default.removeItem(atPath: world.config.mountConfigurationPath)
    try FileManager.default.removeItem(atPath: world.config.mountUserLaunchAgentPath)
    world.state.detach(Components.mounts(ids: ["previews"], config: world.config)[0])
    #expect(try world.actions.missingSavedState(world.config)?.images.map(\.id) == ["archives"])
    #expect(try world.actions.missingSavedState(other) == nil)
}

@Test func onlyTheAgentFileIsEnoughToMissTheList() throws {
    let world = try worldWithoutItsList()
    world.detachAll()
    let error = #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    #expect(error?.exitCode == 78 && error?.message.contains("saved state missing") == true)
    #expect(FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
}

/// Without the list nobody knows the disk either, so a command without --root stops earlier.
@Test func aCommandWithoutARootNamesTheMissingListToo() throws {
    for agent in [true, false] {
        let world = try worldWithoutItsList(agent: agent)
        let error = #expect(throws: CommandError.self) {
            try RootResolver.resolveRoot(explicitRoot: nil, home: world.config.home, environment: [:], runner: world.runner, state: world.state)
        }
        #expect(error?.exitCode == 78 && namesBoth(error?.message))
        #expect(error?.message.contains("--root " + world.config.root.shellQuoted) == true)
        #expect(error?.message.contains("offload setup") == false)
    }
}

@Test func aMacWithoutAnInstallMissesNothing() throws {
    let world = try ComponentWorld()
    world.state.attachOther("/Users/me/other.sparsebundle", at: "/Volumes/other")
    #expect(!world.status().checks.contains { $0.label.lowercased().contains("saved state missing") })
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
}

@Test func theListStaysAsItIsWhileTheDiskIsAway() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let path = world.config.mountConfigurationPath
    let before = try Data(contentsOf: URL(fileURLWithPath: path))
    let away = world.config.root + "-away"
    try FileManager.default.moveItem(atPath: world.config.root, toPath: away)
    defer { try? FileManager.default.moveItem(atPath: away, toPath: world.config.root) }
    _ = world.status()
    _ = Doctor(runner: world.runner, actions: world.actions).run(config: world.config, requireShims: false, validateSimctl: false)
    _ = try? world.actions.reconcile(config: world.config, dryRun: false)
    _ = try? world.install()
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
}

// MARK: - what survives a power loss

/// The name of each file that was synced, and whether the journal was still there.
private final class SyncLog: @unchecked Sendable {
    let seen = LockedBox<[(name: String, journal: Bool)]>([])
    let failing = LockedBox<(String) -> Bool>({ _ in false })

    func run<T>(_ config: StorageConfig, _ work: () throws -> T) rethrows -> T {
        try MountLifecycleFiles.$sync.withValue({ [seen, failing] fd in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return -1 }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let name = (path as NSString).lastPathComponent
            let journal = FileManager.default.fileExists(atPath: MountOperation.path(config))
            seen.update { $0.append((name, journal)) }
            return failing.value(name) ? -1 : 0
        }, operation: work)
    }
}

@Test func theListIsSyncedAndRenamedBeforeTheJournalGoes() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let log = SyncLog()
    try log.run(world.config) {
        _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
    }
    let names = log.seen.value
    let list = try #require(names.lastIndex { $0.name.hasPrefix("mounts.json") })
    let folder = try #require(names.lastIndex { $0.name == "macos-offload" })
    #expect(names[list].journal && names[folder].journal && list < folder)
    // Synced under another name, so a stop halfway leaves the old list.
    #expect(names[list].name != "mounts.json")
    #expect(world.saved()?.components == ["previews"])
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    #expect(try FileManager.default.contentsOfDirectory(atPath: world.config.applicationSupportDirectory).allSatisfy { !$0.contains(".new") })
}

@Test func aFailedSyncOfTheListKeepsTheOldListAndTheJournal() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let before = try Data(contentsOf: URL(fileURLWithPath: world.config.mountConfigurationPath))
    let log = SyncLog()
    log.failing.update { $0 = { $0.hasPrefix("mounts.json") } }
    #expect(throws: CommandError.self) {
        try log.run(world.config) {
            try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
        }
    }
    #expect(try Data(contentsOf: URL(fileURLWithPath: world.config.mountConfigurationPath)) == before)
    #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(world.attached == ["archives", "previews"])
}

@Test func theJournalOutlivesAFolderThatCannotBeSynced() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let log = SyncLog()
    log.run(world.config) {
        // Only the last sync, after the list was removed.
        let list = world.config.mountConfigurationPath
        log.failing.update { $0 = { $0 == "macos-offload" && !FileManager.default.fileExists(atPath: list) } }
        #expect(throws: CommandError.self) {
            try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
        }
    }
    #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
}
