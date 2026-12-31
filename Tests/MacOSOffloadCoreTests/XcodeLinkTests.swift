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

/// A command that starts itself again and again must not hang the tests: the limit gives code 124.
private func start(_ command: [String], _ config: StorageConfig, _ environment: [String] = []) throws -> (code: Int32, out: String, err: String) {
    let arguments = ["-u", "MACOS_OFFLOAD_SHIM_BYPASS", "-u", "XCODE_SHIM_DRY_RUN", "-u", "MACOS_OFFLOAD_ROOT", "HOME=" + config.home,
                     "PATH=" + config.shimDirectory + ":/usr/bin:/bin"] + environment + command
    let result = try SystemCommandRunner().run("/usr/bin/env", arguments: arguments, environment: [:], timeoutSeconds: 60)
    return (result.exitCode, result.stdout, result.stderr)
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
    // The script from before the loop check.
    let current = ShimTemplates.simctl(toolPath: "/opt/homebrew/bin/macos-offload", config: old)
    let before = current.replacingOccurrences(of: ShimTemplates.loopCheck, with: "")
    #expect(before != current && !before.contains("exit 72"))
    try fm.removeItem(atPath: c.simctlShim)
    try write(before, "simctl")
    try install(c, "/opt/homebrew/bin/macos-offload")
    #expect(target(c, "simctl") == "/opt/homebrew/bin/macos-offload")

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
    let real = try start(["/usr/bin/xcrun", "simctl", "help"], c, ["PATH=/usr/bin:/bin"])
    #expect(try start(["simctl", "help"], c).code == real.code)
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

// MARK: - no simctl in the selected developer folder

/// xcrun remembers where it found simctl, whatever PATH says now. Tests must not share that.
private let ownLookup = "xcrun_nocache=1"
private let commandLineTools = ["DEVELOPER_DIR=/Library/Developer/CommandLineTools", ownLookup]

private let hasCommandLineTools = FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools")

/// xcrun then takes the first simctl on PATH, which is the wrapper.
@Test(.enabled(if: hasCommandLineTools), arguments: ["no install", "disk away", "disk there"])
func simctlWithoutAnXcodeStopsAtOnce(_ state: String) throws {
    let (tool, c) = try lab()
    try install(c, tool)
    if state != "no install" { try save(c, ["archives"]) }
    if state == "disk there" { try FileManager.default.createDirectory(atPath: c.root, withIntermediateDirectories: true) }
    for command in [["simctl", "help"], ["simctl", "list"], ["xcrun", "simctl", "list", "runtimes"], ["xcrun", "--sdk", "macosx", "simctl", "help"],
                    ["/usr/bin/xcrun", "simctl", "help"], ["sh", "-c", "/usr/bin/xcrun simctl help; exit $?"],
                    ["env", "MACOS_OFFLOAD_SHIM_BYPASS=1", "simctl", "help"]] {
        let result = try start(command, c, commandLineTools)
        try #require(result.code == 72, "\(command): \(result.code)")
        #expect(result.out.isEmpty && result.err.contains("unable to find utility \"simctl\""), "\(command)")
        #expect(result.err.contains("DEVELOPER_DIR") && result.err.contains("/Library/Developer/CommandLineTools"), "\(command)")
    }
}

@Test(.enabled(if: hasCommandLineTools), arguments: [true, false])
func scriptWrappersStopAtOnceToo(_ hasTool: Bool) throws {
    let (tool, c) = try lab()
    try FileManager.default.createDirectory(atPath: c.shimDirectory, withIntermediateDirectories: true)
    for template in ShimTemplates.renderAll(config: c, toolPath: hasTool ? tool : c.home + "/gone/macos-offload") {
        let path = c.shimDirectory + "/" + template.name
        try template.body.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }
    for command in [["simctl", "help"], ["xcrun", "simctl", "help"], ["/usr/bin/xcrun", "simctl", "help"]] {
        let result = try start(command, c, commandLineTools)
        try #require(result.code == 72, "\(command): \(result.code)")
        #expect(result.err.contains("unable to find utility \"simctl\"") && result.err.contains("xcode-select -s"))
    }
}

/// A simctl that starts another one, as a build script does, below a made-up Xcode.
@Test func aNestedSimctlIsNotALoop() throws {
    let (tool, c) = try lab()
    try install(c, tool)
    let bin = c.home + "/Fake.app/Contents/Developer/usr/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let scripts = ["xcrun": "shift\nexec \(bin.shellQuoted)/simctl \"$@\"\n",
                   "simctl": "echo \"real $1\"\ncase $1 in\nouter) simctl middle;;\nmiddle) /usr/bin/xcrun simctl inner;;\n*) exit 5;;\nesac\n"]
    for (name, body) in scripts {
        try ("#!/bin/sh\n" + body).write(toFile: bin + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
    }
    let result = try start(["simctl", "outer"], c, ["DEVELOPER_DIR=" + c.home + "/Fake.app/Contents/Developer", ownLookup])
    #expect(result.code == 5 && result.out == "real outer\nreal middle\nreal inner\n", "\(result)")
}

@Test func theLoopMessageFitsWhatSelectedTheFolder() {
    for environment in [[:], ["DEVELOPER_DIR": ""]] {
        let text = WrapperRunner.noSimctl(environment: environment)
        #expect(text.contains("Select an Xcode: sudo xcode-select -s") && !text.contains("DEVELOPER_DIR"))
    }
}

// MARK: - the Xcode apps on the disk

@Test func theLinksNameTheXcodeOnTheDiskAndUseOneOnThisMac() throws {
    let (tool, c) = try lab()
    try install(c, tool)
    try save(c, ["xcode-apps"])
    // Always with DEVELOPER_DIR, so that the Xcode of this Mac never starts.
    let away = try start(["xcodebuild", "-list"], c, ["DEVELOPER_DIR=" + c.root + "/Xcode.app/Contents/Developer"])
    #expect(away.code == 69 && away.err.contains(c.root + "/Xcode.app") && away.err.contains("unset DEVELOPER_DIR"), "\(away)")
    #expect(!away.err.contains("derivedDataPath"))
    let here = c.home + "/Xcode.app/Contents/Developer"
    try FileManager.default.createDirectory(atPath: here, withIntermediateDirectories: true)
    let build = try start(["xcodebuild", "-scheme", "App", "-derivedDataPath", "/tmp/dd", "build"], c, ["XCODE_SHIM_DRY_RUN=1", "DEVELOPER_DIR=" + here])
    #expect(build.code == 0 && build.out.contains("/usr/bin/xcodebuild -scheme App"), "\(build)")
}

@Test func theSelectedXcodeComesFromTheVariableOrTheLink() throws {
    let link = try engineTemporaryDirectory() + "/link"
    #expect(WrapperRunner.selectedXcode(environment: [:], links: [link]) == nil)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/A.app/Contents/Developer")
    #expect(WrapperRunner.selectedXcode(environment: ["DEVELOPER_DIR": ""], links: [link]) == "/A.app/Contents/Developer")
    #expect(WrapperRunner.selectedXcode(environment: ["DEVELOPER_DIR": "/B.app"], links: [link]) == "/B.app")
}

// MARK: - install-shims without an install

@Test func installShimsSaysWhenTheWrappersDoNotUseTheDisk() throws {
    let (tool, c) = try lab()
    try FileManager.default.createDirectory(atPath: c.root, withIntermediateDirectories: true)
    func installShims(_ extra: [String] = []) throws -> (code: Int32, out: String, err: String) {
        try start([tool, "install-shims", "--root", c.root, "--home", c.home] + extra, c)
    }
    for extra in [["--dry-run"], []] {
        let result = try installShims(extra)
        #expect(result.code == 0 && result.out.contains("without the disk") && result.out.contains("macos-offload setup"), "\(result)")
    }
    // A script carries the root and uses it.
    let script = try installShims(["--shim-dir", c.home + "/other bin"])
    #expect(script.code == 0 && !script.out.contains("without the disk"))
    try save(c)
    #expect(try !installShims().out.contains("without the disk"))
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
