import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private func eventually(_ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(5)
    while !condition() && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    return condition()
}

private func put(_ text: String, at path: String, mode: Int = 0o644) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

private func names(_ path: String) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] }

private func temporaryConfig() throws -> StorageConfig {
    StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
}

// MARK: - the agent keeps trying while the disk is there

private func agentContext(_ world: ComponentWorld) -> MountAgentContext {
    MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(),
                      flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), retryDelays: [0.05, 0.1])
}

private func attachAttempts(_ world: ComponentWorld) -> Int {
    world.runner.commands.filter { $0.contains("image attach") }.count
}

@Test func agentRetriesAFailedAttachUntilItWorks() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    world.detachAll()
    world.failAttach = ["archives"]
    let before = attachAttempts(world)
    let context = agentContext(world)
    context.trigger()
    // More attempts than there are delays: the last delay repeats.
    #expect(eventually { attachAttempts(world) >= before + 5 })
    world.failAttach = []
    #expect(eventually { world.snapshot()?.state == .ready })
    #expect(world.attached == ["archives"])
}

@Test func agentStopsRetryingWithoutTheDiskOrWhenTheUserHasToAct() throws {
    for needsUser in [false, true] {
        let world = try ComponentWorld()
        _ = try world.install(ComponentRequest(only: ["archives"]))
        world.detachAll()
        let image = try #require(Components.mounts(ids: ["archives"], config: world.config).first).imagePath
        try FileManager.default.removeItem(atPath: needsUser ? image : world.config.root)
        let context = agentContext(world)
        context.trigger()
        #expect(eventually { [.failed, .waitingForVolume].contains(world.snapshot()?.state) })
        Thread.sleep(forTimeInterval: 0.6)
        let settled = world.runner.commands.count
        Thread.sleep(forTimeInterval: 0.6)
        #expect(world.runner.commands.count == settled)
        withExtendedLifetime(context) {}
    }
}

/// A pulled disk can leave a folder that macOS calls dead only later. Another disk can be at its path by then.
@Test(arguments: [false, true]) func agentTriesUntilADeadFolderOfAPulledDiskIsReleased(anotherDisk: Bool) throws {
    let dead = LockedBox(false), wrong = LockedBox(false)
    let world = try ComponentWorld(probe: LateProbe(dead: dead)) { _, arguments in
        guard wrong.value, arguments.first == "info" else { return nil }
        return diskInfo(["VolumeUUID": "FFFF-9999", "FilesystemType": "apfs"])
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".away")
    if anotherDisk {
        try FileManager.default.createDirectory(atPath: world.config.root, withIntermediateDirectories: true)
        wrong.update { $0 = true }
    }
    let context = agentContext(world)
    context.trigger()
    #expect(eventually { world.snapshot()?.lastError?.contains("still mounted") == true }, "\(world.snapshot()?.lastError ?? "")")
    #expect(world.snapshot()?.state == (anotherDisk ? .blockedWrongVolume : .waitingForVolume))
    // Longer than all the delays together.
    Thread.sleep(forTimeInterval: 0.6)
    #expect(world.attached == ["archives"])
    dead.update { $0 = true }
    #expect(eventually { world.attached.isEmpty })
    #expect(eventually { world.snapshot()?.lastError?.contains("still mounted") == false })
    withExtendedLifetime(context) {}
}

/// A folder that stays without a reason cannot be explained afterwards. Seen once on macOS 27.0.
@Test(arguments: ["answers", "no image", "other image", "image there"])
func aFolderThatStaysAfterAPullSaysWhy(kind: String) throws {
    let world = try ComponentWorld(probe: StaticMountProbe(dead: []))
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mount = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".away")
    let image: String? = switch kind {
    case "answers": mount.imagePath
    case "other image": world.config.root + "/lost/Foreign.sparsebundle"
    case "image there": world.config.root + ".away"
    default: nil
    }
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk60s1", mountPoint: mount.mountPoint, fileSystem: "apfs", ownersIgnored: false)],
        attachments: image.map { [DiskImageAttachment(imagePath: $0, devices: ["/dev/disk60"], mountPoints: [mount.mountPoint])] } ?? [])
    let actions = MountActions(runner: world.runner, state: state, probe: StaticMountProbe(dead: []))

    let error = #expect(throws: CommandError.self) { try actions.reconcile(config: world.config, dryRun: false) }

    let reason = switch kind {
    case "answers": "it still answers: alive"
    case "other image": "another image is mounted there"
    case "image there": "its image can still be reached"
    default: "macOS lists no image for it"
    }
    #expect(error?.message.contains("still mounted: \(mount.mountPoint) (\(reason))") == true, "\(error?.message ?? "")")
    #expect(!world.runner.commands.contains { $0.contains("eject force") })
}

@Test func theProbeSaysWhatMacOSAnswered() throws {
    let folder = try engineTemporaryDirectory()
    let live = SystemMountProbe().ask(mountPoint: folder)
    #expect(!live.isDead)
    #expect(live.text == "times ok, sync ok")
    #expect(SystemMountProbe().ask(mountPoint: folder + "/missing").text == "open \(String(cString: strerror(ENOENT)))")
}

private struct LateProbe: MountProbing {
    let dead: LockedBox<Bool>
    func isDead(mountPoint: String) -> Bool { dead.value }
}

// MARK: - tools started for the user can use the terminal

private func fakeXcode(at path: String) throws {
    try FileManager.default.createDirectory(atPath: path + "/Contents/Developer", withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27.0", "CFBundleVersion": "27000"]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
}

/// A process in another group than its terminal's foreground job is stopped when it reads input.
@Test func interactiveToolsStayInTheProcessGroupOfTheTerminal() throws {
    let config = try temporaryConfig()
    try fakeXcode(at: config.xcodeRoot + "/Xcode.app")
    let output = config.home + "/group"
    try XcodesCompatibilityActions(runner: EngineRunner()).run(
        "Xcode.app", command: ["/bin/sh", "-c", #"/bin/ps -o pgid= -p $$ > "$1""#, "test", output], config: config)
    #expect(text(output)?.trimmingCharacters(in: .whitespacesAndNewlines) == String(getpgrp()))
}

@Test func interactiveToolsReportExitCodesAndSignals() throws {
    let config = try temporaryConfig()
    try fakeXcode(at: config.xcodeRoot + "/Xcode.app")
    let tool = XcodesCompatibilityActions(runner: EngineRunner())
    for (script, code) in [("exit 7", Int32(7)), ("kill -INT $$", 130), ("kill -TERM $$", 143)] {
        let failure = #expect(throws: ExitRequested.self) {
            try tool.run("Xcode.app", command: ["/bin/sh", "-c", script], config: config)
        }
        #expect(failure?.code == code)
    }
}

// MARK: - shims written by 0.3.3

@Test func shimsFromAnOldVersionAreReplacedAfterTheToolMoved() throws {
    for old in ["/usr/local/bin/macos-offload", "/tmp/It's old/macos-offload"] {
        let config = try temporaryConfig()
        let options = " --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) \"$@\""
        let start = "#!/bin/zsh\nset -euo pipefail\n\n"
        let bodies = [
            "xcrun": start + "if [ \"${1:-}\" = \"simctl\" ]; then\n  shift\n  exec \(old.shellQuoted) wrap-simctl\(options)\nfi\n\n"
                + "exec \(old.shellQuoted) wrap-xcrun\(options)",
            "simctl": start + "exec \(old.shellQuoted) wrap-simctl\(options)",
            "xcodebuild": start + "exec \(old.shellQuoted) wrap-xcodebuild\(options)"
        ]
        for (name, body) in bodies { try put(body, at: config.shimDirectory + "/" + name, mode: 0o755) }
        let shims = StorageActions(runner: EngineRunner())
        _ = try shims.installShims(config: config, toolPath: "/opt/homebrew/bin/macos-offload", dryRun: false)
        for name in bodies.keys {
            let path = config.shimDirectory + "/" + name
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path) == "/opt/homebrew/bin/macos-offload")
        }
        // The path in an old shim is no way around the comparison.
        let path = config.shimDirectory + "/simctl"
        for changed in [bodies["simctl"]! + "\necho edited",
                        bodies["simctl"]!.replacingOccurrences(of: "exec ", with: "touch /tmp/x; exec ")] {
            try FileManager.default.removeItem(atPath: path)
            try put(changed, at: path)
            #expect(throws: CommandError.self) {
                try shims.installShims(config: config, toolPath: "/opt/homebrew/bin/macos-offload", dryRun: false)
            }
            #expect(text(path) == changed)
        }
    }
}

// MARK: - failed copies do not stay behind in secret

/// Copies, then fails like a disk that filled up. Can also refuse to delete.
private final class FailingFiles: FileManager, @unchecked Sendable {
    var keeps = false
    override func copyItem(atPath source: String, toPath destination: String) throws {
        try super.copyItem(atPath: source, toPath: destination)
        throw CommandError("No space left on device")
    }
    override func removeItem(atPath path: String) throws {
        if keeps { throw CommandError("Device not configured") }
        try super.removeItem(atPath: path)
    }
}

@Test(arguments: [false, true])
func failedAdoptionAndImportRemoveOrNameTheirCopy(_ keeps: Bool) throws {
    let config = try temporaryConfig()
    let app = config.home + "/Xcode.app"
    try fakeXcode(at: app)
    let dmg = config.home + "/Runtime.dmg"
    try put("image", at: dmg)
    let files = FailingFiles()
    files.keeps = keeps
    let tool = XcodesCompatibilityActions(runner: EngineRunner(), fileManager: files)
    let attempts: [(String, () throws -> Void)] = [
        (config.xcodeRoot, { _ = try tool.adopt(app, config: config, dryRun: false) }),
        (config.runtimeInstallers, { _ = try tool.importRuntime(dmg, config: config, dryRun: false) })
    ]
    for (folder, attempt) in attempts {
        let failure = #expect(throws: CommandError.self) { try attempt() }
        #expect(failure?.message.contains("No space left") == true)
        let left = names(folder).filter { $0.hasPrefix(".offload-") || $0.hasPrefix(".runtime-") }
        #expect(left.count == (keeps ? 1 : 0))
        if let name = left.first { #expect(failure?.message.contains(folder + "/" + name) == true) }
    }
    #expect(text(dmg) == "image" && FileManager.default.fileExists(atPath: app))
}

@Test func failedVerificationOfAnAdoptedXcodeRemovesTheCopy() throws {
    let config = try temporaryConfig()
    let app = config.home + "/Xcode.app"
    try fakeXcode(at: app)
    let runner = EngineRunner { executable, arguments in
        executable == "/usr/bin/codesign" && arguments.last != app
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "bad signature") : nil
    }
    #expect(throws: CommandError.self) {
        try XcodesCompatibilityActions(runner: runner).adopt(app, config: config, dryRun: false)
    }
    #expect(!names(config.xcodeRoot).contains { $0.hasPrefix(".offload-") })
}

/// A killed copy cannot clean up. The next run says where it is.
@Test func adoptionAndImportNameCopiesLeftByAnInterruptedRun() throws {
    let config = try temporaryConfig()
    let app = config.home + "/Xcode.app"
    try fakeXcode(at: app)
    let dmg = config.home + "/Runtime.dmg"
    try put("image", at: dmg)
    let oldApp = config.xcodeRoot + "/.offload-1.app"
    let oldImage = config.runtimeInstallers + "/.runtime-1"
    try put("part", at: oldApp + "/part")
    try put("part", at: oldImage)
    let tool = XcodesCompatibilityActions(runner: EngineRunner())
    #expect(try tool.adopt(app, config: config, dryRun: false).contains { $0.contains(oldApp) })
    #expect(try tool.importRuntime(dmg, config: config, dryRun: false).contains { $0.contains(oldImage) })
    #expect(text(oldApp + "/part") == "part" && text(oldImage) == "part")

    // They can be the reason that a new copy does not fit.
    let other = config.home + "/Other.app"
    try fakeXcode(at: other)
    let failure = #expect(throws: CommandError.self) { try tool.adopt(other, config: config, dryRun: true, freeBytes: { _ in 0 }) }
    #expect(failure?.exitCode == 73 && failure?.message.contains(oldApp) == true)
}

@Test func failedDownloadNamesWhatItLeftOnTheDisk() throws {
    for partial in [false, true] {
        let config = try temporaryConfig()
        let bin = try engineTemporaryDirectory()
        try put("#!/bin/sh\n[ \(partial ? 1 : 0) = 1 ] && echo part > \"$5/Runtime.dmg\"\nexit 9\n", at: bin + "/xcodes", mode: 0o755)
        let tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": bin + ":/bin"])
        let failure = #expect(throws: (any Error).self) {
            try tool.download("27", config: config, runtime: true, dryRun: false, cache: bin, freeBytes: { _ in .max })
        }
        let left = names(config.runtimeInstallers)
        #expect(left.count == (partial ? 1 : 0))
        if let name = left.first {
            #expect((failure as? CommandError)?.exitCode == 9)
            #expect((failure as? CommandError)?.message.contains(config.runtimeInstallers + "/" + name) == true)
        } else {
            #expect(failure as? ExitRequested == ExitRequested(code: 9))
        }
    }
}

/// Without aria2, xcodes downloads through the temporary folder of the system on the internal
/// disk, whatever TMPDIR says, and an interrupted run leaves the file there. With aria2 Xcode can
/// still install the runtime on this Mac.
@Test(arguments: [false, true])
func downloadsWithoutAria2MindTheInternalDisk(_ hasAria2: Bool) throws {
    let config = try temporaryConfig()
    let (bin, cache) = (try engineTemporaryDirectory(), try engineTemporaryDirectory())
    if hasAria2 { try put("#!/bin/sh\n", at: bin + "/aria2c", mode: 0o755) }
    try put("other app", at: cache + "/CFNetworkDownload_old.tmp")
    try put("#!/bin/sh\necho part > '\(cache)/CFNetworkDownload_new.tmp'\nexit 130\n", at: bin + "/xcodes", mode: 0o755)
    let tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": bin + ":/bin"])
    func plan(free: Int64) throws -> [String] {
        try tool.download("iOS 17.5", config: config, runtime: true, dryRun: true, cache: cache) { $0 == cache ? free : .max }
    }
    #expect(try plan(free: .max).contains { $0.contains("aria2") && $0.contains(cache) } == !hasAria2)
    let full = #expect(throws: CommandError.self) { try plan(free: 1) }
    #expect(full?.exitCode == 73 && full?.message.contains("brew install aria2") == !hasAria2)
    if hasAria2 { return }
    let stopped = #expect(throws: CommandError.self) {
        try tool.download("iOS 17.5", config: config, runtime: true, dryRun: false, cache: cache) { _ in .max }
    }
    #expect(stopped?.exitCode == 130)
    #expect(stopped?.message.contains(cache + "/CFNetworkDownload_new.tmp") == true)
    #expect(stopped?.message.contains("_old") == false)
    #expect(names(cache).count == 2)
}

// MARK: - settings that cannot be restored stop an uninstall before it starts

private enum Removal: CaseIterable { case all, component, restore }

@Test(arguments: Removal.allCases, [false, true])
private func uninstallChecksXcodesSettingsBeforeItDetachesAnything(_ removal: Removal, editedShell: Bool) throws {
    let running = LockedBox(false)
    let app = LockedBox([String: String]())
    let world = try ComponentWorld { executable, arguments in
        if executable == "/bin/ps", running.value {
            return ProcessResult(exitCode: 0, stdout: "\(getuid()) 432 /Applications/Xcodes.app/Contents/MacOS/Xcodes", stderr: "")
        }
        guard executable == "/usr/bin/defaults" else { return nil }
        if arguments.first == "write" { app.update { $0[arguments[2]] = arguments.last } }
        if arguments.first == "delete" { app.update { $0[arguments[2]] = nil } }
        let data = try! PropertyListSerialization.data(fromPropertyList: app.value, format: .xml, options: 0)
        return ProcessResult(exitCode: 0, stdout: String(decoding: data, as: UTF8.self), stderr: "")
    }
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["xcode-apps", "archives"]))
    let attached = world.attached
    _ = try XcodesSettings(config: world.config, runner: world.runner).configure(shell: true, app: true, dryRun: false)
    let shell = world.config.home + "/.zshrc"
    let block = try #require(text(shell))
    if editedShell {
        try put(block.replacingOccurrences(of: "export ", with: "export  "), at: shell)
    } else {
        running.update { $0 = true }
    }
    func remove() throws {
        switch removal {
        case .all: _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
        case .component:
            _ = try world.actions.uninstall(components: ComponentRequest(only: ["xcode-apps"]), config: world.config, dryRun: false)
        case .restore: _ = try world.actions.restore(config: world.config, dryRun: false)
        }
    }
    let before = world.runner.commands.count
    let failure = #expect(throws: CommandError.self) { try remove() }
    #expect(failure?.message.contains(editedShell ? ".zshrc" : "Xcodes.app") == true)
    #expect(!world.runner.commands.dropFirst(before).contains { $0.contains("eject") })
    #expect(world.attached == attached)
    try MountOperation.requireClear(world.config)

    running.update { $0 = false }
    try put(block, at: shell)
    try remove()
    #expect(app.value.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: shell))
}

// MARK: - a launcher is no reason to refuse the storage

private enum Blocked: CaseIterable { case linkedFolder, ownScript, readOnlyFolder }

@Test(arguments: Blocked.allCases)
private func defaultInstallSkipsALauncherItCannotWrite(_ blocked: Blocked) throws {
    let world = try ComponentWorld()
    let folder = world.config.home + "/.local/bin"
    let files = FileManager.default
    try files.createDirectory(atPath: world.config.home + "/.local", withIntermediateDirectories: true)
    switch blocked {
    case .linkedFolder:
        try files.createDirectory(atPath: world.config.home + "/dotfiles", withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: folder, withDestinationPath: world.config.home + "/dotfiles")
    case .ownScript: try put("mine", at: folder + "/brew", mode: 0o755)
    case .readOnlyFolder: try files.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
    }
    let actions = try world.install()
    // A program without a launcher here is not mentioned. Every Mac has swift.
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let hasBrew = blocked == .ownScript || path.components(separatedBy: ":").contains { access($0 + "/brew", X_OK) == 0 }
    let name = hasBrew ? "brew" : "swift"
    #expect(actions.contains { $0.contains("Warning") && $0.contains(name) && $0.contains("normal cache") })
    #expect(world.attached.contains("devices"))
    #expect(world.saved()?.components?.contains("homebrew") == true)
    #expect(names(world.config.home + "/dotfiles").isEmpty)
    // Launchers for the programs of this Mac can still go next to your own script.
    if blocked != .ownScript { #expect(names(folder).isEmpty) }
    if blocked == .ownScript { #expect(text(folder + "/brew") == "mine") }
    // Repair works too, and asking for the component by name still reports the problem.
    _ = try world.install()
    if hasBrew { #expect(throws: (any Error).self) { try world.install(ComponentRequest(only: ["homebrew"])) } }
    #expect(world.attached.contains("devices"))
}

// MARK: - named device sets

@Test func namedDeviceSetsNeedTheDiskWhenTheirFolderIsManaged() throws {
    let config = try temporaryConfig()
    for (id, sets) in [("test-devices", ["testing", "test", "xctest", "xctesting"]), ("previews", ["previews", "pv"])] {
        let mounts = Components.mounts(ids: [id], config: config)
        for set in sets {
            #expect(ShimPolicy.simctl(["--set", set, "list", "devices"], config: config, mounts: mounts) == .requiresStorage, "\(set)")
            #expect(ShimPolicy.xcrun(["simctl", "--set", set, "boot", "A"], config: config, mounts: mounts) == .requiresStorage, "\(set)")
            #expect(ShimPolicy.simctl(["--set", set, "list"], config: config, mounts: Components.mounts(ids: ["devices"], config: config))
                == .passThrough, "\(set)")
        }
        // simctl takes these as ordinary paths. Its names are case-sensitive.
        for path in ["playgrounds", "Testing", "Previews"] {
            #expect(ShimPolicy.simctl(["--set", path, "list"], config: config, mounts: mounts) == .passThrough, "\(path)")
        }
    }
}
