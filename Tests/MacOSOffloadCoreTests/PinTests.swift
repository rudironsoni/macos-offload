import Foundation
import Testing
@testable import MacOSOffloadCore

private func pinned(_ world: ComponentWorld) -> [String]? { world.saved()?.pinned }

@Test func exceptOnAFirstInstallKeepsTheComponentOnTheMac() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(except: ["archives"]))
    #expect(pinned(world) == ["archives"])
    #expect(!world.attached.contains("archives"))

    // A profile does not bring it back, and says why.
    let actions = try world.install(ComponentRequest(profile: .standard))
    #expect(!world.attached.contains("archives"))
    #expect(actions.contains { $0.contains("archives") && $0.contains("mounts install --only archives") })
    // A plain repair and the agent keep the list.
    _ = try world.install()
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    #expect(pinned(world) == ["archives"])

    let archives = try #require(try world.actions.componentStatuses(config: world.config).first { $0.id == "archives" })
    #expect(archives.pinned && !archives.installed)
    #expect(try world.actions.componentStatuses(config: world.config).filter(\.pinned).count == 1)

    _ = try world.install(ComponentRequest(only: ["archives"]))
    #expect(world.attached.contains("archives"))
    #expect(pinned(world) == nil)
}

@Test func aDryRunSavesNoPin() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    _ = try world.install(ComponentRequest(except: ["devices"]), dryRun: true)
    #expect(pinned(world) == nil)
}

/// On an existing install --except adds nothing, but the choice is saved.
@Test func exceptOnAnExistingInstallPinsOnlyWhatIsNotInstalled() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try world.install(ComponentRequest(except: ["devices", "archives"]))
    #expect(world.attached == ["archives"])
    #expect(pinned(world) == ["devices"])
    _ = try world.install(ComponentRequest(profile: .standard, except: ["previews"]))
    #expect(!world.attached.contains("devices") && !world.attached.contains("previews"))
    #expect(world.attached.contains("derived-data"))
    #expect(pinned(world) == ["devices", "previews"])
}

@Test func uninstallOfAComponentKeepsItOnTheMac() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices", "archives", "previews"]))
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: true)
    #expect(pinned(world) == nil)
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
    #expect(pinned(world) == ["archives"])
    _ = try world.install(ComponentRequest(profile: .standard))
    #expect(!world.attached.contains("archives"))
}

@Test func aFailedInstallKeepsThePin() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["previews"]))
    _ = try world.install(ComponentRequest(except: ["archives"]))
    world.failAttach = ["archives"]
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives"])) }
    #expect(pinned(world) == ["archives"])
}

@Test func theNoteAboutMoreComponentsLeavesOutPinnedOnes() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data"]))
    _ = try world.install(ComponentRequest(except: ["archives", "docker"]))
    let components = try world.actions.componentStatuses(config: world.config)
    let report = MountStatusReport(checks: [DoctorCheck(.pass, "Mount derived-data is mounted at /x")], components: components)
    let notes = MountStatusFormatter.messages(for: report).filter { $0.hasPrefix("NOTE") }
    #expect(notes.count == 2 && notes.contains { $0.contains("previews") })
    #expect(!notes.contains { $0.contains("archives") || $0.contains("docker") })
}

/// What 0.3.3 and the versions before the pin know about this file.
private struct OlderFile: Codable, Equatable {
    var schemaVersion: Int
    var rootPath: String
    var volumeUUID: String
    var components: [String]?
}

@Test func olderVersionsReadAFileWithPinsAndTheOtherWayAround() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let before = try JSONDecoder().decode(OlderFile.self, from: Data(contentsOf: URL(fileURLWithPath: world.config.mountConfigurationPath)))
    #expect(try !String(contentsOfFile: world.config.mountConfigurationPath, encoding: .utf8).contains("pinned"))
    _ = try world.install(ComponentRequest(except: ["devices"]))
    #expect(try String(contentsOfFile: world.config.mountConfigurationPath, encoding: .utf8).contains("pinned"))
    let after = try JSONDecoder().decode(OlderFile.self, from: Data(contentsOf: URL(fileURLWithPath: world.config.mountConfigurationPath)))
    #expect(before == after)

    // A pin that a newer version made for a component unknown here is kept and does no harm.
    try world.writeSaved(#"{"components":["archives"],"pinned":["time-machine"],"rootPath":"\#(world.config.root)","schemaVersion":2,"volumeUUID":"local:\#(world.config.root)"}"#)
    _ = try world.install(ComponentRequest(only: ["previews"]))
    #expect(pinned(world) == ["time-machine"])
}

@Test func aComponentThatWasMovedBackStaysOnTheMac() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let notes = try world.install(ComponentRequest(except: ["archives"]))
    #expect(notes.contains { $0.contains("mounts restore --only archives") })
    _ = try world.actions.restore(config: world.config, only: ["archives"], dryRun: false, freeBytes: { _ in .max })
    #expect(world.saved()?.components == ["previews"] && pinned(world) == ["archives"])
}
