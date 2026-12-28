import Foundation
import Testing
@testable import MacOSOffloadCore

private let names = ["xcrun", "simctl", "xcodebuild"]

/// Every link that a test starts must be in `<temporary home>/.local/bin`. From another folder
/// the tool would use the real home of this Mac.
private func lab() throws -> (tool: String, config: StorageConfig) {
    let base = try engineTemporaryDirectory()
    try FileManager.default.createDirectory(atPath: base + "/home", withIntermediateDirectories: true)
    return (try #require(productTool(), "macos-offload is not built next to the tests"),
            StorageConfig(root: base + "/no-disk", home: base + "/home"))
}

private func productTool() -> String? {
    var folder = URL(fileURLWithPath: Bundle(for: EngineRunner.self).bundlePath)
    for _ in 0..<4 {
        folder = folder.deletingLastPathComponent()
        let candidate = folder.appendingPathComponent("macos-offload").path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    return nil
}

private func start(_ command: [String], _ config: StorageConfig) throws -> (code: Int32, out: String, err: String) {
    let process = Process()
    let (out, err) = (Pipe(), Pipe())
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["-u", "MACOS_OFFLOAD_SHIM_BYPASS", "-u", "XCODE_SHIM_DRY_RUN", "HOME=" + config.home,
                         "PATH=" + config.shimDirectory + ":/usr/bin:/bin"] + command
    process.standardOutput = out
    process.standardError = err
    try process.run()
    let texts = [out, err].map { String(decoding: $0.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
    process.waitUntilExit()
    return (process.terminationStatus, texts[0], texts[1])
}

private func install(_ config: StorageConfig, _ tool: String) throws {
    _ = try StorageActions(runner: EngineRunner()).installShims(config: config, toolPath: tool, dryRun: false)
}

private func target(_ config: StorageConfig, _ name: String) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: config.shimDirectory + "/" + name)
}

private func save(_ config: StorageConfig, _ ids: [String] = ["devices", "derived-data", "archives"], uuid: String = "local:away") throws {
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: uuid, components: ids),
                                  config: config, fileManager: .default)
}

@Test func theXcodeWrappersAreLinksToTheTool() throws {
    let (_, c) = try lab()
    try install(c, "/opt/homebrew/bin/macos-offload")
    for name in names { #expect(target(c, name) == "/opt/homebrew/bin/macos-offload") }
    // Again, after the tool moved.
    try install(c, "/usr/local/bin/macos-offload")
    for name in names { #expect(target(c, name) == "/usr/local/bin/macos-offload") }
    #expect(try FileManager.default.contentsOfDirectory(atPath: c.shimDirectory).sorted() == names.sorted())
}

@Test func oldScriptWrappersBecomeLinksAndForeignFilesStay() throws {
    let (_, c) = try lab()
    let fm = FileManager.default
    try fm.createDirectory(atPath: c.shimDirectory, withIntermediateDirectories: true)
    let old = c.replacingRoot("/Volumes/Old Disk")
    func write(_ body: String, _ name: String) throws { try body.write(toFile: c.shimDirectory + "/" + name, atomically: true, encoding: .utf8) }
    for template in ShimTemplates.renderAll(config: old, toolPath: "/opt/homebrew/bin/macos-offload") { try write(template.body, template.name) }
    // The exact script of 0.3.3.
    let legacy = "#!/bin/zsh\nset -euo pipefail\n\nexec /opt/homebrew/bin/macos-offload wrap-xcodebuild --root '/Volumes/Old Disk' --home \(c.home.shellQuoted) \"$@\""
    try write(legacy, "xcodebuild")
    try install(c, "/opt/homebrew/bin/macos-offload")
    for name in names { #expect(target(c, name) == "/opt/homebrew/bin/macos-offload") }

    // Nothing is replaced when one file is not ours, whether a file or a link.
    let foreign = c.shimDirectory + "/xcrun"
    for make in [{ try "mine".write(toFile: foreign, atomically: true, encoding: .utf8) },
                 { try fm.createSymbolicLink(atPath: foreign, withDestinationPath: "/usr/bin/true") }] {
        try fm.removeItem(atPath: foreign)
        try make()
        #expect(throws: CommandError.self) { try install(c, "/usr/local/bin/macos-offload") }
        #expect(target(c, "simctl") == "/opt/homebrew/bin/macos-offload")
        #expect(target(c, "xcrun") != "/usr/local/bin/macos-offload")
        #expect(fm.fileExists(atPath: foreign))
    }
}

@Test func aFolderThatDoesNotLeadToTheHomeKeepsAScript() throws {
    let (_, c) = try lab()
    let custom = StorageConfig(root: c.root, home: c.home, shimDirectory: c.home + "/other bin")
    try install(custom, "/opt/homebrew/bin/macos-offload")
    let body = try String(contentsOfFile: custom.xcrunShim, encoding: .utf8)
    #expect(target(custom, "xcrun") == nil)
    #expect(body.contains("--home " + c.home.shellQuoted))
    #expect(FileManager.default.isExecutableFile(atPath: custom.xcrunShim))

    // For the user's own home every folder works.
    #expect(WrapperCall(path: "/anywhere/bin/simctl")?.home == NSHomeDirectory())
    #expect(WrapperCall(path: c.home + "/.local/bin/xcrun")?.home == c.home)
    #expect(WrapperCall(path: "/opt/homebrew/bin/macos-offload") == nil)
}

@Test func uninstallRemovesBothKindsOfWrappersAndNothingElse() throws {
    let (_, c) = try lab()
    try install(c, "/gone/macos-offload")
    let script = try #require(ShimTemplates.renderAll(config: c, toolPath: "/gone/macos-offload").first { $0.name == "simctl" })
    try FileManager.default.removeItem(atPath: c.simctlShim)
    try script.body.write(toFile: c.simctlShim, atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(atPath: c.xcrunShim)
    try "mine".write(toFile: c.xcrunShim, atomically: true, encoding: .utf8)

    let lines = StorageActions.removeShims(config: c)

    #expect(try FileManager.default.contentsOfDirectory(atPath: c.shimDirectory) == ["xcrun"])
    #expect(lines.contains { $0.contains(c.xcrunShim) && $0.hasPrefix("Kept") })
    #expect(StorageActions.removeShims(config: c.replacingRoot("/x")).count == 1)
}

@Test func aFullUninstallTakesTheWrappersWithIt() throws {
    let (c, _) = try engineFixture()
    try save(c, uuid: "local:" + c.root)
    try install(c, "/opt/homebrew/bin/macos-offload")
    _ = try MountActions(runner: EngineRunner(), state: FakeMountState()).uninstall(config: c, scope: .user, unload: false, dryRun: false)
    #expect(try FileManager.default.contentsOfDirectory(atPath: c.shimDirectory).isEmpty)
}

// MARK: - started by their name

@Test func withoutAnInstallTheLinksRunTheRealTools() throws {
    let (tool, c) = try lab()
    try install(c, tool)
    let version = try start(["xcrun", "--version"], c)
    #expect(version.code == 0 && version.out.contains("xcrun version") && version.err.isEmpty)
    #expect(try start(["xcrun", "sh", "-c", "exit 41"], c).code == 41)
    #expect(try start(["simctl", "help"], c).code == 0)
    // A command that would need the disk is not refused either.
    #expect(!(try start(["xcodebuild", "-project", "/nowhere.xcodeproj"], c)).err.contains("was not started"))
}

@Test func withTheDiskAwayTheLinksExplainAndRefuse() throws {
    let (tool, c) = try lab()
    try install(c, tool)
    try save(c)
    for command in [["simctl", "list", "devices"], ["xcrun", "simctl", "list"], ["xcrun", "--sdk", "iphoneos", "simctl", "boot", "A B"]] {
        let result = try start(command, c)
        #expect(result.code == 69 && result.out.isEmpty && result.err.contains("simctl was not started"), "\(command)")
    }
    #expect(try start(["xcodebuild", "-scheme", "App"], c).code == 69)
    #expect(try start(["xcrun", "--version"], c).code == 0)
    #expect(!FileManager.default.fileExists(atPath: c.root))
}

@Test func anUnfinishedOperationOrADamagedRecordStillStopsABuild() throws {
    let (tool, c) = try lab()
    try install(c, tool)
    try FileManager.default.createDirectory(atPath: c.applicationSupportDirectory, withIntermediateDirectories: true)
    try "{}".write(toFile: MountOperation.path(c), atomically: true, encoding: .utf8)
    let journal = try start(["xcodebuild", "-scheme", "App"], c)
    #expect(journal.code == 75 && journal.err.contains("mounts recover"))
    try FileManager.default.removeItem(atPath: MountOperation.path(c))

    try "broken".write(toFile: c.mountConfigurationPath, atomically: true, encoding: .utf8)
    #expect(try start(["simctl", "list"], c).code != 0)
    #expect(try start(["simctl", "list"], c).err.contains("simctl was not started"))
    #expect(try start(["xcrun", "--version"], c).code == 0)
}

@Test func aLinkWithoutTheToolLeavesTheSystemToolOnThePath() throws {
    let (_, c) = try lab()
    try install(c, c.home + "/gone/macos-offload")
    #expect(try start(["xcrun", "--version"], c).out.contains("xcrun version"))
    #expect(try start(["zsh", "-fc", "xcrun --version"], c).out.contains("xcrun version"))
}

// MARK: - speed

@Test func aHealthyDiskNeedsNoDiskutil() throws {
    let (c, _) = try engineFixture()
    let uuid = try #require(URL(fileURLWithPath: c.root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
    func check(uuid: String, attached: Bool, dead: Bool = false) throws -> [String] {
        try save(c, uuid: uuid)
        try MountLifecycleFiles.write(snapshot: MountLifecycleSnapshot(state: .ready, rootPath: c.root, volumeUUID: uuid,
                                                                       mountedIDs: ["devices", "derived-data", "archives"]),
                                      config: c, fileManager: .default)
        let mounts = Components.mounts(ids: ["devices", "derived-data", "archives"], config: c)
        let state = FakeMountState(
            mounts: mounts.map { MountEntry(device: "/dev/disk9s1", mountPoint: $0.mountPoint, fileSystem: "apfs", ownersIgnored: false) },
            attachments: mounts.map {
                DiskImageAttachment(imagePath: attached ? $0.imagePath : "/other.sparsebundle", devices: ["/dev/disk9"], mountPoints: [$0.mountPoint])
            })
        let runner = EngineRunner()
        let probe = StaticMountProbe(dead: dead ? [c.deviceMount] : [])
        let actions = MountActions(runner: runner, state: state, probe: probe)
        // Everything that is not healthy goes on to the full check, which fails with this runner.
        if attached, !dead, uuid != "AAAA" { try actions.reconcileInstalled(config: c) }
        else { #expect(throws: CommandError.self) { try actions.reconcileInstalled(config: c) } }
        return runner.commands
    }
    #expect(try check(uuid: uuid, attached: true).isEmpty)
    #expect(try !check(uuid: uuid, attached: false).isEmpty)
    #expect(try !check(uuid: uuid, attached: true, dead: true).isEmpty)
    #expect(try !check(uuid: "AAAA", attached: true).isEmpty)
}
