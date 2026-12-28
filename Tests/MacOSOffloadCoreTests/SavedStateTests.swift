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
