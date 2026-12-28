import Foundation
import Testing
@testable import MacOSOffloadCore

/// launchd with several labels.
private final class Labels: @unchecked Sendable {
    let loaded = LockedBox<Set<String>>([])
    let refuses = LockedBox(false)

    func answer(_ executable: String, _ arguments: [String]) -> ProcessResult? {
        guard executable == "/bin/launchctl", let last = arguments.last else { return nil }
        let label = (last as NSString).lastPathComponent.replacingOccurrences(of: ".plist", with: "")
        let missing = ProcessResult(exitCode: 113, stdout: "", stderr: "Could not find service")
        switch arguments.first {
        case "print": return loaded.value.contains(label) ? ProcessResult(exitCode: 0, stdout: "\tstate = running\n\tpid = 9\n", stderr: "") : missing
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
