import Foundation
import Testing
@testable import MacOSOffloadCore

/// A Mac with a login value and one shell file. zsh runs for real, the rest is made up.
private struct XcodesWorld {
    let config: StorageConfig
    let login: LockedBox<String>
    let zdotdir: LockedBox<String>
    let runner: EngineRunner
    var settings: XcodesSettings { XcodesSettings(config: config, runner: runner) }
    var rc: String { config.home + "/.zshrc" }

    init(login prior: String = "") throws {
        config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        let login = LockedBox(prior)
        let zdotdir = LockedBox("")
        self.login = login
        self.zdotdir = zdotdir
        runner = EngineRunner { exe, args in
            if exe == "/usr/bin/env" { return ProcessResult(exitCode: 0, stdout: zdotdir.value + "\n", stderr: "") }
            guard exe == "/bin/launchctl" else { return nil }
            switch args.first {
            case "getenv": return ProcessResult(exitCode: 0, stdout: login.value, stderr: "")
            case "setenv": login.update { $0 = args.last ?? "" }
            case "unsetenv": login.update { $0 = "" }
            default: break
            }
            return nil
        }
        try FileManager.default.createDirectory(atPath: config.xcodeRoot, withIntermediateDirectories: true)
    }

    func unplug() throws { try FileManager.default.moveItem(atPath: config.root, toPath: config.root + ".away") }
    func plug(at root: String? = nil) throws { try FileManager.default.moveItem(atPath: config.root + ".away", toPath: root ?? config.root) }

    /// What a new shell gets. `launchctl` in the block is replaced by the made up value.
    func shell(inherited: String? = nil, file: String? = nil) throws -> String {
        let body = try String(contentsOfFile: file ?? rc, encoding: .utf8).replacingOccurrences(of: "/bin/launchctl", with: "fake")
        let script = config.home + "/test.zsh"
        try "fake() { print -r -- \(login.value.shellQuoted) }\n\(body)\nprint -r -- \"${XCODES_DIRECTORY-unset}|${offload_dir-clean}\"\n"
            .write(toFile: script, atomically: true, encoding: .utf8)
        let result = try SystemCommandRunner().run("/usr/bin/env", arguments: ["-i"] + (inherited.map { ["XCODES_DIRECTORY=" + $0] } ?? [])
            + ["/bin/zsh", "-f", script], environment: [:])
        #expect(result.stderr.isEmpty, "\(result.stderr)")
        return result.stdout.trimmingCharacters(in: .newlines)
    }
}

private func block(_ directory: String) -> String {
    "\n# >>> macos-offload XCODES_DIRECTORY >>>\nexport XCODES_DIRECTORY=\(directory.shellQuoted)\n# <<< macos-offload XCODES_DIRECTORY <<<\n"
}

// MARK: - login value

@Test(arguments: ["", "/Applications/Mine"])
func theLoginValueFollowsTheDisk(_ prior: String) throws {
    let w = try XcodesWorld(login: prior)
    _ = try w.settings.configure(shell: false, app: false, dryRun: false)
    #expect(w.login.value == w.config.xcodeRoot)
    try w.unplug()
    for _ in 0..<2 { try w.settings.refresh() }
    #expect(w.login.value == prior)
    // A value that the user set while the disk was away is not ours to clear.
    w.login.update { $0 = "/elsewhere" }
    try w.settings.refresh()
    #expect(w.login.value == "/elsewhere")

    try w.plug()
    try w.settings.refresh()
    #expect(w.login.value == w.config.xcodeRoot)
    try w.unplug()
    try w.settings.refresh()
    _ = try w.settings.remove(dryRun: false)
    #expect(w.login.value == prior)
}

@Test func theLoginValueFollowsARenamedDiskAndIsClearedAfterIt() throws {
    let w = try XcodesWorld()
    _ = try w.settings.configure(shell: true, app: false, dryRun: false)
    let moved = w.config.replacingRoot(w.config.root + " 1")
    try w.unplug()
    try w.plug(at: moved.root)
    let there = XcodesSettings(config: moved, runner: w.runner)
    try there.refresh()
    #expect(w.login.value == moved.xcodeRoot)
    #expect(try w.shell(inherited: w.config.xcodeRoot) == moved.xcodeRoot + "|clean")
    // The same command again is fine there, and the block does not need to change.
    _ = try there.configure(shell: true, app: false, dryRun: false)
    #expect(there.checks(strict: false).first { $0.label.contains(".zshrc") }?.status == .pass)
    // Unplugged from there. The saved root is asked again.
    try FileManager.default.moveItem(atPath: moved.root, toPath: w.config.root + ".away")
    try w.settings.refresh()
    #expect(w.login.value.isEmpty)
}

// MARK: - .zshrc

@Test func theShellBlockIsSilentWithoutTheDisk() throws {
    let w = try XcodesWorld()
    try "export KEEP=1\n".write(toFile: w.rc, atomically: true, encoding: .utf8)
    _ = try w.settings.configure(shell: true, app: false, dryRun: false)
    #expect(try w.shell() == w.config.xcodeRoot + "|clean")
    // Before the agent has set the login value, and with it.
    w.login.update { $0 = "" }
    #expect(try w.shell() == w.config.xcodeRoot + "|clean")
    try w.unplug()
    #expect(try w.shell() == "unset|clean")
    // A terminal that was opened before the unplug hands on the old value.
    #expect(try w.shell(inherited: w.config.xcodeRoot) == "unset|clean")
    #expect(try w.shell(inherited: "/Applications") == "/Applications|clean")
    _ = try w.settings.remove(dryRun: false)
    #expect(try String(contentsOfFile: w.rc, encoding: .utf8) == "export KEEP=1\n")
}

@Test func anOldShellBlockIsReplacedOnceAndOnlyWhenItIsOurs() throws {
    let w = try XcodesWorld()
    let old = block(w.config.xcodeRoot)
    // As 0.3.3 left it: no new fields in the record.
    let record = w.config.applicationSupportDirectory + "/xcodes-settings.json"
    func start(_ text: String) throws {
        try FileManager.default.createDirectory(atPath: w.config.applicationSupportDirectory, withIntermediateDirectories: true)
        let saved: [String: Any] = ["installed": w.config.xcodeRoot, "block": old, "createdShellFile": false]
        try JSONSerialization.data(withJSONObject: saved).write(to: URL(fileURLWithPath: record))
        try text.write(toFile: w.rc, atomically: true, encoding: .utf8)
    }
    try start("a=1\n\(old)b=2\n")
    #expect(w.settings.checks(strict: false).contains { $0.status == .warn && $0.humanLine.contains("install-profile --shell") })
    _ = try w.settings.configure(shell: true, app: false, dryRun: false)
    let text = try String(contentsOfFile: w.rc, encoding: .utf8)
    #expect(!text.contains(old) && text.hasPrefix("a=1\n") && text.hasSuffix("b=2\n"))
    #expect(text.components(separatedBy: "# >>> macos-offload XCODES_DIRECTORY >>>").count == 2)
    _ = try w.settings.configure(shell: true, app: false, dryRun: false)
    #expect(try String(contentsOfFile: w.rc, encoding: .utf8) == text)
    _ = try w.settings.remove(dryRun: false)
    #expect(try String(contentsOfFile: w.rc, encoding: .utf8) == "a=1\nb=2\n")

    // A later failure puts the old block back.
    try start("a=1\n" + old)
    var undo: (() throws -> Void)?
    _ = try w.settings.configure(shell: true, app: false, dryRun: false) { undo = $0 }
    try undo?()
    #expect(try String(contentsOfFile: w.rc, encoding: .utf8) == "a=1\n" + old)

    let edited = "a=1\n" + old.replacingOccurrences(of: "export", with: "typeset -x")
    try start(edited)
    #expect(throws: CommandError.self) { try w.settings.configure(shell: true, app: false, dryRun: false) }
    #expect(try String(contentsOfFile: w.rc, encoding: .utf8) == edited)
}

@Test func theShellBlockGoesWhereZshReadsIt() throws {
    let w = try XcodesWorld()
    let folder = try engineTemporaryDirectory()
    w.zdotdir.update { $0 = folder }
    _ = try w.settings.configure(shell: true, app: false, dryRun: false)
    #expect(!FileManager.default.fileExists(atPath: w.rc))
    #expect(try w.shell(file: folder + "/.zshrc") == w.config.xcodeRoot + "|clean")
    // The setting changed later. The block is still found, and doctor says what to do.
    w.zdotdir.update { $0 = "" }
    let check = try #require(w.settings.checks(strict: false).first { $0.label.contains(".zshrc") })
    #expect(check.status == .warn && check.humanLine.contains("uninstall-profile"))
    _ = try w.settings.remove(dryRun: false)
    #expect(!FileManager.default.fileExists(atPath: folder + "/.zshrc"))
}

@Test func doctorSaysHowToMoveTheXcodesAppFolders() throws {
    let w = try XcodesWorld()
    let app = LockedBox<[String: String]>([:])
    let runner = EngineRunner { exe, args in
        guard exe == "/usr/bin/defaults" else { return nil }
        if args.first == "write" { app.update { $0[args[2]] = args.last } }
        let data = try? PropertyListSerialization.data(fromPropertyList: app.value, format: .xml, options: 0)
        return ProcessResult(exitCode: 0, stdout: String(decoding: data ?? Data(), as: UTF8.self), stderr: "")
    }
    _ = try XcodesSettings(config: w.config, runner: runner).configure(shell: false, app: true, dryRun: false)
    let moved = w.config.replacingRoot(w.config.root + " 1")
    try w.unplug()
    try w.plug(at: moved.root)
    let there = XcodesSettings(config: moved, runner: runner)
    func check() -> DoctorCheck? { there.checks(strict: false).first { $0.label.contains("Xcodes.app") } }
    #expect(check()?.status == .fail && check()?.humanLine.contains("xcodes install-profile --app") == true)
    try there.refresh()
    _ = try there.configure(shell: false, app: true, dryRun: false)
    #expect(app.value["installPath"] == moved.xcodeRoot && check()?.status == .pass)
}

// MARK: - runtimes

private func lab() throws -> (config: StorageConfig, bin: String) {
    (StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory()), try engineTemporaryDirectory())
}

@Test(arguments: [("iOS 18.0", "iOS", "18.0"), ("ios 26.2", "iOS", "26.2"), ("tvOS 18", "tvOS", "18"), ("watchOS 11.1", "watchOS", "11.1"), ("visionOS 2.0", "visionOS", "2.0")])
func newRuntimesAreDownloadedByXcodeItself(_ version: String, _ platform: String, _ number: String) throws {
    let (config, bin) = try lab()
    let calls = LockedBox<[(String, [String], [String: String])]>([])
    var tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": bin, "HOME": "/Users/someone"]) { exe, args, env in
        calls.update { $0.append((exe, args, env)) }
        try Data().write(to: URL(fileURLWithPath: args[3] + "/Runtime Name.dmg"))
        return 0
    }
    tool.places = try placesWithAnXcode()
    let plan = try tool.download(version, config: config, runtime: true, dryRun: true, cache: bin, freeBytes: { _ in .max })
    #expect(plan.contains { $0.contains("/usr/bin/xcodebuild -downloadPlatform \(platform) -exportPath") && $0.contains("-buildVersion \(number)") })
    #expect(calls.value.isEmpty && !FileManager.default.fileExists(atPath: config.runtimeInstallers))

    // No xcodes and no aria2 here, and neither is needed.
    let done = try tool.download(version, config: config, runtime: true, dryRun: false, cache: bin, freeBytes: { _ in .max })
    let call = try #require(calls.value.first)
    #expect(call.0 == "/usr/bin/xcodebuild")
    #expect(call.1.prefix(3) == ["-downloadPlatform", platform, "-exportPath"] && Array(call.1[4...]) == ["-buildVersion", number] + (number.hasPrefix("26") ? ["-architectureVariant", "arm64"] : []))
    #expect(call.1[3].hasPrefix(config.runtimeInstallers + "/"))
    // Apple's tool signs in and keeps its settings as always. Only its temporary files move.
    #expect(call.2["TMPDIR"] == config.tmp + "/" && call.2["HOME"] == "/Users/someone")
    #expect(done.contains { $0.contains("xcodebuild -importPlatform") && $0.contains("/Runtime\\ Name.dmg") || $0.contains("/Runtime Name.dmg'") })
}

@Test(arguments: ["iOS 17.5", "watchOS 10.0", "visionOS 1.2", "iOS 18.0 beta", "iOS", "27.0"])
func otherRuntimesStillComeFromXcodes(_ version: String) throws {
    let (config, bin) = try lab()
    for name in ["xcodes", "aria2c"] {
        try "#!/bin/sh\n".write(toFile: bin + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
    }
    let calls = LockedBox<[String]>([])
    let tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": bin]) { exe, args, _ in
        calls.update { $0.append(([exe] + args.prefix(3)).joined(separator: " ")) }
        try Data().write(to: URL(fileURLWithPath: try #require(args.last) + "/Runtime.dmg"))
        return 0
    }
    _ = try tool.download(version, config: config, runtime: true, dryRun: false, cache: bin, freeBytes: { _ in .max })
    #expect(calls.value == ["\(bin)/xcodes runtimes download \(version)"])
}

@Test func aFailedAppleDownloadKeepsItsExitCodeAndNamesTheTool() throws {
    let (config, bin) = try lab()
    let leaves = LockedBox(false)
    var made = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": bin]) { _, args, _ in
        if leaves.value { try Data().write(to: URL(fileURLWithPath: args[3] + "/part")) }
        return 70
    }
    made.places = try placesWithAnXcode()
    let tool = made
    func download() throws { _ = try tool.download("iOS 26.0", config: config, runtime: true, dryRun: false, cache: bin, freeBytes: { _ in .max }) }
    let clean = #expect(throws: ExitRequested.self) { try download() }
    #expect(clean?.code == 70)
    #expect(try FileManager.default.contentsOfDirectory(atPath: config.runtimeInstallers).isEmpty)
    leaves.update { $0 = true }
    let partial = #expect(throws: CommandError.self) { try download() }
    #expect(partial?.exitCode == 70 && partial?.message.hasPrefix("xcodebuild stopped") == true)
}

@Test func anInstallerOnTheSameVolumeNeedsNoSpace() throws {
    let (config, _) = try lab()
    let source = config.root + "/Huge.dmg"
    try Data("image".utf8).write(to: URL(fileURLWithPath: source))
    try #require(truncate(source, 1 << 50) == 0)
    defer { try? FileManager.default.removeItem(atPath: source) }
    let plan = try XcodesCompatibilityActions(runner: EngineRunner()).importRuntime(source, config: config, dryRun: true)
    #expect(plan.contains { $0.contains("Clone") })
    #expect(plan.contains { $0.contains("not tested with a real Apple runtime") })
}

@Test func aSecondRuntimeImageNamesTheSteps() throws {
    let (config, _) = try lab()
    let source = config.home + "/New.dmg"
    try "new".write(toFile: source, atomically: true, encoding: .utf8)
    let tool = XcodesCompatibilityActions(runner: EngineRunner())
    let first = try tool.importRuntime(source, config: config, dryRun: false)
    #expect(first.contains { $0.contains("mounts install --profile yolo --only runtime-image") })
    func refusal(_ ids: [String]?) throws -> String {
        try ids.map {
            try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: "local:" + config.root, components: $0),
                                          config: config, fileManager: .default)
        }
        return #expect(throws: CommandError.self) { try tool.importRuntime(source, config: config, dryRun: false) }?.message ?? ""
    }
    let none = try refusal(nil)
    #expect(none.contains(config.runtimeInstallers + "/Runtime.dmg") && none.contains("runtime-import") && !none.contains("mounts uninstall"))
    #expect(try refusal(["devices", "runtime-image"]).contains("macos-offload mounts uninstall --only runtime-image"))
    // --only does not remove the last component, so another one goes in first.
    let only = steps(try refusal(["runtime-image"]))
    #expect(only.first?.hasPrefix("macos-offload mounts install --only runtime-installers ") == true, "\(only)")
    #expect(only.dropFirst().first?.hasPrefix("macos-offload mounts uninstall --only runtime-image ") == true, "\(only)")
    #expect(try String(contentsOfFile: config.runtimeInstallers + "/Runtime.dmg", encoding: .utf8) == "new")
}

/// Does what the command line does with one printed step. Only `rm` and this tool are known.
private func follow(_ step: String, _ c: StorageConfig, _ actions: MountActions, _ tool: XcodesCompatibilityActions) throws {
    var words = step.split(separator: " ").map { $0.trimmingCharacters(in: ["'"]) }
    func option(_ name: String) -> String? {
        guard let index = words.firstIndex(of: name), index + 1 < words.count else { return nil }
        defer { words.removeSubrange(index...(index + 1)) }
        return words[index + 1]
    }
    if words.first == "rm" {
        try #require(words.count == 2 && words[1].hasPrefix(c.root + "/"))
        return try FileManager.default.removeItem(atPath: words[1])
    }
    // Without --home the command would use the home of this Mac.
    let home = try #require(option("--home"), "\(step)")
    try #require(home == c.home)
    let root = try RootResolver.resolveRoot(explicitRoot: option("--root"), home: home, environment: [:])
    let config = StorageConfig(root: root, home: home)
    let profile = option("--profile")
    let only = option("--only")
    let request = try ComponentRequest.parse(profile: profile, only: only, except: nil)
    switch words.dropFirst().joined(separator: " ") {
    case "mounts uninstall" where !request.isEmpty:
        _ = try actions.uninstall(components: request, config: config, dryRun: false)
    case "mounts install":
        _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false, components: request)
    default:
        try #require(words.count == 4 && Array(words[1...2]) == ["xcodes", "runtime-import"], "\(step)")
        _ = try tool.importRuntime(words[3], config: config, dryRun: false)
    }
}

/// launchd with the one agent of a home.
private func fakeLaunchd(_ loaded: LockedBox<Bool>, _ arguments: [String], login: LockedBox<String> = LockedBox("")) -> ProcessResult {
    switch arguments.first {
    case "getenv": return ProcessResult(exitCode: 0, stdout: login.value, stderr: "")
    case "setenv": login.update { $0 = arguments.last ?? "" }
    case "unsetenv": login.update { $0 = "" }
    case "print" where !loaded.value: return ProcessResult(exitCode: 113, stdout: "", stderr: "")
    case "bootstrap": loaded.update { $0 = true }
    case "bootout": loaded.update { $0 = false }
    default: break
    }
    return ProcessResult(exitCode: 0, stdout: "", stderr: "")
}

private func steps(_ message: String?) -> [String] {
    (message ?? "").split(separator: "\n").filter { $0.hasPrefix("  ") }.map { String($0.dropFirst(2)) }
}

@Test(arguments: [["runtime-image"], ["archives", "runtime-image"]], [true, false])
func theStepsForAnotherRuntimeImageWorkInOrder(_ ids: [String], _ load: Bool) throws {
    let (loaded, login) = (LockedBox(load), LockedBox(""))
    let world = try ComponentWorld { exe, args in exe == "/bin/launchctl" ? fakeLaunchd(loaded, args, login: login) : nil }
    let (c, fm) = (world.config, FileManager.default)
    let image = c.runtimeInstallers + "/Runtime.dmg"
    try fm.removeItem(atPath: image)
    try "old".write(toFile: image, atomically: true, encoding: .utf8)
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ids), config: c, fileManager: .default)
    Components.mounts(ids: ids, config: c).forEach(world.state.attach)
    _ = try StorageActions(runner: world.runner).installShims(config: c, toolPath: "/tmp/macos-offload", dryRun: false)
    let rc = c.home + "/.zshrc"
    try "export KEEP=1\n".write(toFile: rc, atomically: true, encoding: .utf8)
    _ = try XcodesSettings(config: c, runner: world.runner).configure(shell: true, app: false, dryRun: false)
    let block = try String(contentsOfFile: rc, encoding: .utf8)
    let source = c.home + "/New.dmg"
    try "new".write(toFile: source, atomically: true, encoding: .utf8)
    let tool = XcodesCompatibilityActions(runner: world.runner)

    let message = #expect(throws: CommandError.self) { try tool.importRuntime(source, config: c, dryRun: false) }?.message
    var list = steps(message)
    try #require(list.count > 2)
    let install = list.removeLast()
    if ids == ["runtime-image"] {
        // The mount in memory is not read-only, so the record stands in for the first install.
        #expect(list.removeFirst().hasPrefix("macos-offload mounts install --only runtime-installers "))
        let saved = try #require(world.saved())
        try MountLifecycleFiles.write(configuration: saved.with(components: ids + ["runtime-installers"], profile: nil), config: c, fileManager: .default)
    }
    for step in list { try follow(step, c, world.actions, tool) }
    #expect(try String(contentsOfFile: image, encoding: .utf8) == "new")
    #expect(!world.attached.contains("runtime-image") && !world.attached.contains("runtimes") && world.attached.count == ids.count - 1)
    // A mount in memory is not read-only, so the last check of the install stops it here. The
    // whole way runs with a real image below.
    let stop = #expect(throws: CommandError.self) { try follow(install, c, world.actions, tool) }
    #expect(stop?.message.contains("expected a read-only runtime mount") == true, "\(stop?.message ?? "")")
    // Nothing else of the install goes, also when the runtimes are its only component.
    #expect(login.value == c.xcodeRoot && loaded.value == load)
    #expect(try String(contentsOfFile: rc, encoding: .utf8) == block)
    #expect(try fm.contentsOfDirectory(atPath: c.shimDirectory).sorted() == ["simctl", "xcodebuild", "xcrun"])
}

/// Real disk images, a made-up launchd.
private struct DiskRunner: CommandRunning {
    let loaded: LockedBox<Bool>
    var login = LockedBox("")
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        try run(executable, arguments: arguments, environment: environment, timeoutSeconds: 300)
    }
    func run(_ executable: String, arguments: [String], environment: [String: String], timeoutSeconds: TimeInterval) throws -> ProcessResult {
        if executable == "/bin/launchctl" { return fakeLaunchd(loaded, arguments, login: login) }
        // Which folder zsh reads is a setting of this Mac.
        if executable == "/usr/bin/env" { return ProcessResult(exitCode: 0, stdout: "\n", stderr: "") }
        return try SystemCommandRunner().run(executable, arguments: arguments, environment: environment, timeoutSeconds: timeoutSeconds)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aRealRuntimeImageIsReplacedWithThePrintedSteps() throws {
    let (c, fm) = (try lab().0, FileManager.default)
    func image(_ name: String) throws -> String {
        let folder = try engineTemporaryDirectory()
        let bundle = folder + "/Library/Developer/CoreSimulator/Profiles/Runtimes/\(name).simruntime"
        try fm.createDirectory(atPath: bundle, withIntermediateDirectories: true)
        try name.write(toFile: bundle + "/marker", atomically: true, encoding: .utf8)
        let result = try SystemCommandRunner().run("/usr/bin/hdiutil", arguments: ["create", "-fs", "APFS", "-format", "UDZO", "-srcfolder", folder, c.home + "/\(name).dmg"])
        try #require(result.succeeded, "\(result.stderr)")
        return c.home + "/\(name).dmg"
    }
    let loaded = LockedBox(false)
    let runner = DiskRunner(loaded: loaded)
    let actions = MountActions(runner: runner, state: SystemMountState(), reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let tool = XcodesCompatibilityActions(runner: runner)
    let mount = try #require(Components.mounts(ids: ["runtime-image"], config: c).first)
    defer { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    _ = try tool.importRuntime(try image("Old"), config: c, dryRun: false)
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: true, dryRun: false,
                            components: ComponentRequest(profile: .yolo, only: ["runtime-image"]))
    #expect(fm.fileExists(atPath: c.imageProfiles + "/Runtimes/Old.simruntime/marker") && loaded.value)
    _ = try tool.installProfile(config: c, toolPath: "/tmp/macos-offload", load: true, dryRun: false, shell: true)
    let block = try String(contentsOfFile: c.home + "/.zshrc", encoding: .utf8)
    let new = try image("New")
    let list = steps(#expect(throws: CommandError.self) { try tool.importRuntime(new, config: c, dryRun: false) }?.message)
    #expect(list.count == 5)
    for step in list { try follow(step, c, actions, tool) }
    #expect(try fm.contentsOfDirectory(atPath: c.imageProfiles + "/Runtimes") == ["New.simruntime"])
    #expect(loaded.value && runner.login.value == c.xcodeRoot)
    #expect(try String(contentsOfFile: c.home + "/.zshrc", encoding: .utf8) == block)
    _ = try actions.uninstall(config: c, scope: .user, unload: true, dryRun: false)
}

/// `runtimes` and `runtime-image` exclude each other, so the way to a runtime that Xcode sees
/// takes the image out first. The import itself runs with a real image in PhaseSevenTests.
@Test(arguments: [["archives", "runtime-image"], ["runtime-image"]])
func theStepsToARuntimeForXcodeWorkNextToTheImage(_ ids: [String]) throws {
    let loaded = LockedBox(true)
    let world = try ComponentWorld { exe, args in exe == "/bin/launchctl" ? fakeLaunchd(loaded, args) : nil }
    let c = world.config
    try FileManager.default.removeItem(atPath: c.runtimeInstallers + "/Runtime.dmg")
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ids), config: c, fileManager: .default)
    Components.mounts(ids: ids, config: c).forEach(world.state.attach)
    let source = c.home + "/New.dmg"
    try "new".write(toFile: source, atomically: true, encoding: .utf8)
    let tool = XcodesCompatibilityActions(runner: world.runner)
    let text = try tool.importRuntime(source, config: c, dryRun: false).joined(separator: "\n")
    let way = try #require(text.components(separatedBy: "For Xcode and xcodebuild too: ").last?.split(separator: "\n").first)
    var list = String(way).components(separatedBy: ", then ")
    try #require(list.count == (ids.count == 1 ? 4 : 3), "\(text)")
    if ids.count == 1 {
        // The mount in memory is not read-only, so the record stands in for the first install.
        #expect(list.removeFirst().hasPrefix("macos-offload mounts install --only runtime-installers "))
        let saved = try #require(world.saved())
        try MountLifecycleFiles.write(configuration: saved.with(components: ids + ["runtime-installers"], profile: nil), config: c, fileManager: .default)
    }
    for step in list.dropLast() { try follow(step, c, world.actions, tool) }
    let installed = try Components.installedIDs(saved: world.saved())
    #expect(installed.contains("runtimes") && !installed.contains("runtime-image"), "\(installed)")
    #expect(list.last?.hasPrefix("macos-offload xcodes runtime-import ") == true)
}

/// Makes every copy wait until something else was saved.
private final class WaitingFiles: FileManager, @unchecked Sendable {
    let isSaved: @Sendable () -> Bool
    init(_ isSaved: @escaping @Sendable () -> Bool) { self.isSaved = isSaved; super.init() }
    override func copyItem(atPath source: String, toPath target: String) throws {
        let end = ContinuousClock.now + .seconds(5)
        while !isSaved(), .now < end { usleep(5_000) }
        try super.copyItem(atPath: source, toPath: target)
    }
}

/// A runtime has more than ten gigabytes, and the agent cannot save without the lock.
@Test func imagesThatStayMountedAreSavedWhileARuntimeIsCopied() throws {
    let world = try ComponentWorld()
    let c = world.config
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives"]))
    try FileManager.default.removeItem(atPath: c.runtimeInstallers + "/Runtime.dmg")
    let source = c.home + "/New.dmg"
    try "new".write(toFile: source, atomically: true, encoding: .utf8)
    let syncer = RecordingSyncer()
    let archives = c.mountArchivesMount
    var tool = XcodesCompatibilityActions(runner: world.runner, fileManager: WaitingFiles { syncer.synced.contains(archives) })
    var saver = world.actions
    saver.syncer = syncer
    saver.saveInterval = 0.01
    tool.saver = saver
    _ = try tool.importRuntime(source, config: c, dryRun: false)
    #expect(syncer.synced.contains(archives))
    let count = syncer.synced.count
    usleep(50_000)
    #expect(syncer.synced.count == count)
}

/// The folder that `xcodebuild -downloadPlatform` writes.
@Test func theFolderFromXcodeIsImportedByTheImageInIt() throws {
    let world = try ComponentWorld()
    let c = world.config
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives"]))
    try FileManager.default.removeItem(atPath: c.runtimeInstallers + "/Runtime.dmg")
    let bundle = c.home + "/iOS.exportedBundle", folder = bundle + "/AssetData/Restore"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let tool = XcodesCompatibilityActions(runner: world.runner)
    // No image, and an image that is only a link.
    let outside = c.home + "/Other.dmg"
    try "other".write(toFile: outside, atomically: true, encoding: .utf8)
    for _ in 0..<2 {
        let error = #expect(throws: CommandError.self) { try tool.importRuntime(bundle, config: c, dryRun: false) }
        #expect(error?.message.contains("exactly one") == true, "\(error?.message ?? "")")
        try? FileManager.default.createSymbolicLink(atPath: folder + "/Link.dmg", withDestinationPath: outside)
    }
    try "new".write(toFile: folder + "/Apple.dmg", atomically: true, encoding: .utf8)
    _ = try tool.importRuntime(bundle, config: c, dryRun: false)
    #expect(try String(contentsOfFile: c.runtimeInstallers + "/Runtime.dmg", encoding: .utf8) == "new")
}

@Test func theStoredRuntimeImageIsNotImportedOverItself() throws {
    let (c, _) = try lab()
    let fm = FileManager.default
    let stored = c.runtimeInstallers + "/Runtime.dmg"
    try fm.createDirectory(atPath: c.runtimeInstallers, withIntermediateDirectories: true)
    try "only copy".write(toFile: stored, atomically: true, encoding: .utf8)
    let tool = XcodesCompatibilityActions(runner: EngineRunner())
    // The same file by another name: other letters, another path, a hard link.
    try fm.createSymbolicLink(atPath: c.home + "/disk", withDestinationPath: c.root)
    try fm.linkItem(atPath: stored, toPath: c.root + "/Linked.dmg")
    for ids in [nil, ["devices", "runtime-image"]] {
        if let ids {
            try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ids),
                                          config: c, fileManager: .default)
        }
        for path in [stored, stored.replacingOccurrences(of: "Runtime.dmg", with: "RUNTIME.DMG"), c.root + "/Linked.dmg",
                     c.home + "/disk" + stored.dropFirst(c.root.count)] {
            for dryRun in [true, false] {
                let error = #expect(throws: CommandError.self) { try tool.importRuntime(path, config: c, dryRun: dryRun) }
                #expect(error?.exitCode == 78 && error?.message.contains("already in place") == true, "\(path)")
                #expect(error?.message.contains("rm ") == false)
                #expect(error?.message.contains("mounts install") == (ids == nil))
            }
        }
    }
    #expect(try String(contentsOfFile: stored, encoding: .utf8) == "only copy")
}

/// iOS 26 has a folder like this one. Half a runtime must never look like a whole one.
@Test(arguments: [true, false])
func aRuntimeWithProtectedPartsNamesTheWholeImage(_ isFolder: Bool) throws {
    let (c, _) = try lab()
    let fm = FileManager.default
    let source = c.home + "/iOS.simruntime", part = source + "/Contents/protected"
    try fm.createDirectory(atPath: source + "/Contents", withIntermediateDirectories: true)
    if isFolder { try fm.createDirectory(atPath: part, withIntermediateDirectories: false) } else { try Data().write(to: URL(fileURLWithPath: part)) }
    try #require(chmod(part, 0) == 0)
    defer { chmod(part, 0o700) }
    let tool = XcodesCompatibilityActions(runner: EngineRunner())
    for dryRun in [true, false] {
        let error = #expect(throws: CommandError.self) { try tool.importRuntime(source, config: c, dryRun: dryRun) }
        #expect(error?.exitCode == 78)
        #expect(error?.message.contains(part) == true && error?.message.contains("runtime-import /path/to/Runtime.dmg") == true, "\(error?.message ?? "")")
    }
}

@Test func experimentalComponentsSaySo() {
    func title(_ id: String) -> String { Components.all.first { $0.id == id }?.title ?? "" }
    #expect(title("runtime-image").contains("experimental, not tested with a real"))
    // Tested with Apple's runtimes on macOS 26 and 27, but one unplug on macOS 27 left the folder behind.
    #expect(title("runtimes").contains("experimental") && !title("runtimes").contains("not tested"))
}

// MARK: - adopt

private func xcode(at path: String, build: String = "27000") throws {
    try FileManager.default.createDirectory(atPath: path + "/Contents/Developer", withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27", "CFBundleVersion": build]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
}

private final class TrashFiles: FileManager, @unchecked Sendable {
    let trashed = LockedBox<[String]>([])
    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        trashed.update { $0.append(url.path) }
        try removeItem(at: url)
    }
}

@Test func adoptSaysWhyTheOriginalStaysAndFinishesLater() throws {
    let (config, _) = try lab()
    let app = config.home + "/Xcode 27.app"
    try xcode(at: app)
    let selected = LockedBox(app + "/Contents/Developer")
    let runner = EngineRunner { exe, _ in exe == "/usr/bin/xcode-select" ? ProcessResult(exitCode: 0, stdout: selected.value + "\n", stderr: "") : nil }
    let files = TrashFiles()
    func adopt(_ environment: [String: String] = [:], confirm: ((String) -> Bool)? = { _ in true }) throws -> String {
        try XcodesCompatibilityActions(runner: runner, fileManager: files, environment: environment)
            .adopt(app, config: config, dryRun: false, confirmRemoval: confirm).joined(separator: "\n")
    }
    let again = "macos-offload xcodes adopt \(app.shellQuoted)"
    let inUse = try adopt()
    #expect(inUse.contains(XcodesCompatibilityActions.recovery) && inUse.contains(again))
    #expect(FileManager.default.fileExists(atPath: config.xcodeRoot + "/Xcode 27.app"))
    selected.update { $0 = "/Library/Developer/CommandLineTools" }
    let variable = try adopt(["DEVELOPER_DIR": app])
    #expect(variable.contains("unset DEVELOPER_DIR") && variable.contains(again) && variable.contains("already"))
    #expect(try adopt(confirm: { _ in false }).contains(again))
    #expect(files.trashed.value.isEmpty)

    let done = try adopt()
    #expect(files.trashed.value == [app])
    // In the order of the steps that setup prints: the space goes free last.
    let order = ["Moved original to Trash", "xcodebuild -runFirstLaunch", "build and run a simulator", "Empty the Trash only when that works"]
    let places = order.compactMap { done.range(of: $0)?.lowerBound }
    #expect(places.count == order.count && places == places.sorted(), "\(done)")
    #expect(done.components(separatedBy: "Empty the Trash").count == 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: config.xcodeRoot) == ["Xcode 27.app"])
}

@Test func adoptNeverTrustsADifferentCopy() throws {
    let (config, _) = try lab()
    let app = config.home + "/Xcode.app"
    let dest = config.xcodeRoot + "/Xcode.app"
    try xcode(at: app)
    try xcode(at: dest, build: "26000")
    let files = TrashFiles()
    let bad = LockedBox(false)
    let runner = EngineRunner { exe, args in
        exe == "/usr/bin/codesign" && bad.value && args.last == dest ? ProcessResult(exitCode: 1, stdout: "", stderr: "bad") : nil
    }
    let tool = XcodesCompatibilityActions(runner: runner, fileManager: files, environment: [:])
    #expect(throws: CommandError.self) { try tool.adopt(app, config: config, dryRun: false) { _ in true } }
    try xcode(at: dest)
    bad.update { $0 = true }
    #expect(throws: CommandError.self) { try tool.adopt(app, config: config, dryRun: false) { _ in true } }
    #expect(files.trashed.value.isEmpty)
}

@Test func doctorWarnsWithoutAria2() throws {
    let (config, bin) = try lab()
    func check() -> DoctorCheck? {
        XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": bin]).doctor(config: config, requireXcodes: false, strict: false)
            .checks.first { $0.label.contains("aria2") }
    }
    #expect(check()?.status == .warn && check()?.humanLine.contains("brew install aria2") == true)
    try "#!/bin/sh\n".write(toFile: bin + "/aria2c", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/aria2c")
    #expect(check()?.status == .pass)
}
