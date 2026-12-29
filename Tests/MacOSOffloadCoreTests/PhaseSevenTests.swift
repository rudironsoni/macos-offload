import Foundation
import Testing
@testable import MacOSOffloadCore

private func sevenConfig() throws -> StorageConfig {
    StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
}

@Test func phaseSevenComponentsKeepRuntimeAlternativesExclusive() throws {
    let c = try sevenConfig()
    #expect(try Components.select(.none).contains("runtime-installers"))
    let yolo = try Components.select(ComponentRequest(profile: .yolo))
    #expect(yolo.contains("xcode-apps") && yolo.contains("runtimes"))
    #expect(!yolo.contains("runtime-image"))
    #expect(throws: CommandError.self) { try Components.select(ComponentRequest(only: ["xcode-apps"])) }
    #expect(throws: CommandError.self) { try Components.select(ComponentRequest(profile: .yolo, only: ["runtimes","runtime-image"])) }
    let mounts = Components.mounts(ids: ["devices","runtimes","xcode-apps"], config: c)
    #expect(mounts.map(\.id) == ["xcode-apps","runtimes","devices"])
    #expect(mounts.allSatisfy { $0.mountPoint.hasPrefix(c.home + "/") })
    let readOnly = try #require(Components.mounts(ids: ["runtime-image"], config: c).first)
    #expect(readOnly.imagePath.hasSuffix("/RuntimeInstallers/Runtime.dmg"))
    #expect(throws: CommandError.self) {
        try MountActions(runner: EngineRunner(), state: FakeMountState()).install(config: c, toolPath: "/tmp/macos-offload",
            scope: .user, load: false, dryRun: false, components: ComponentRequest(profile: .yolo, only: ["runtime-image"]))
    }
    #expect(!FileManager.default.fileExists(atPath: c.mountConfigurationPath))
}

@Test func phaseSevenAbsentDiskRefusesManagedBuildAndRuntimeBootButLeavesGitAlone() throws {
    let c = try sevenConfig()
    for (id,kind,args) in [("xcode-apps",WrapperKind.xcodebuild,["build"]),("runtimes",.simctl,["boot","A"]),("runtime-image",.simctl,["boot","A"])] {
        let mounts = Components.mounts(ids: [id], config: c)
        let plan = WrapperRunner.plan(kind, arguments: args, config: c, environment: [:], mounts: mounts, applications: "/nowhere") {
            throw CommandError(MountActions.rootUnavailable)
        }
        guard case .refuse = plan else { Issue.record("unexpected fallback for \(id)"); continue }
    }
    let git = WrapperRunner.plan(.xcrun, arguments: ["git","status"], config: c, environment: [:],
        mounts: Components.mounts(ids: ["xcode-apps"], config: c)) { Issue.record("git accessed storage"); return c }
    #expect(git == .exec(executable: "/usr/bin/xcrun", arguments: ["git","status"], environment: [:], warning: nil))
}

@Test func phaseSevenDoctorExplainsBrokenExternalSelection() throws {
    let c = try sevenConfig()
    let runner = EngineRunner { exe, _ in
        if exe == "/usr/bin/xcode-select" {
            return ProcessResult(exitCode: 0, stdout: c.xcodeRoot + "/Xcode.app/Contents/Developer\n", stderr: "")
        }
        return nil
    }
    let checks = XcodesCompatibilityActions(runner: runner).doctor(config: c, requireXcodes: false, strict: false).checks
    #expect(checks.contains { $0.status == .fail && $0.humanLine.contains("sudo xcode-select -s /Library/Developer/CommandLineTools") })
    #expect(checks.contains { $0.label.contains("Xcodes.app") })
    #expect(checks.contains { $0.label.contains("login") })
    #expect(!runner.commands.contains { $0.contains("sudo") })
}

@Test func phaseSevenLoginAndAppSettingsAreOptInReversibleAndIdempotent() throws {
    let c = try sevenConfig()
    let fm = FileManager.default
    let rc = c.home + "/.zshrc"
    try "export KEEP=1".write(toFile: rc, atomically: true, encoding: .utf8)
    let app = LockedBox(["installPath": "/Old", "unrelated": "yes"])
    let launch = LockedBox("/Prior")
    let running = LockedBox(false)
    let runner = EngineRunner { exe, args in
        if exe == "/bin/ps", running.value { return ProcessResult(exitCode: 0, stdout: "\(getuid()) 432 /Applications/Xcodes.app/Contents/MacOS/Xcodes", stderr: "") }
        if exe == "/bin/launchctl" {
            if args.first == "getenv" { return ProcessResult(exitCode: 0, stdout: launch.value, stderr: "") }
            if args.first == "setenv" { launch.update { $0 = args.last! } }
        }
        if exe == "/usr/bin/defaults" {
            if args.first == "export" {
                let data = try! PropertyListSerialization.data(fromPropertyList: app.value, format: .xml, options: 0)
                return ProcessResult(exitCode: 0, stdout: String(decoding: data, as: UTF8.self), stderr: "")
            }
            if args.first == "write" { app.update { $0[args[2]] = args.last } }
            if args.first == "delete" { app.update { $0[args[2]] = nil } }
        }
        return nil
    }
    let settings = XcodesSettings(config: c, runner: runner)
    running.update { $0 = true }
    #expect(throws: CommandError.self) { try settings.configure(shell: true, app: true, dryRun: false) }
    #expect(launch.value == "/Prior")
    running.update { $0 = false }
    for _ in 0..<2 { _ = try settings.configure(shell: true, app: true, dryRun: false) }
    #expect(try String(contentsOfFile: rc, encoding: .utf8).components(separatedBy: "export XCODES_DIRECTORY=").count == 2)
    #expect(app.value["installPath"] == c.xcodeRoot)
    #expect(app.value["localPath"]?.hasPrefix(c.root + "/") == true)
    launch.update { $0 = "" }
    try settings.refresh()
    #expect(launch.value == c.xcodeRoot)
    _ = try settings.remove(dryRun: false)
    #expect(app.value == ["installPath": "/Old", "unrelated": "yes"])
    #expect(launch.value == "/Prior")
    #expect(try String(contentsOfFile: rc, encoding: .utf8) == "export KEEP=1")
    #expect(fm.fileExists(atPath: rc))
}

@Test func phaseSevenAdoptionVerifiesSignatureAndKeepsOriginal() throws {
    let c = try sevenConfig()
    let source = c.home + "/Xcode 27.app"
    try FileManager.default.createDirectory(atPath: source + "/Contents/Developer", withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27.0", "CFBundleVersion": "27000"]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: source + "/Contents/Info.plist"))
    let valid = LockedBox(false)
    let runner = EngineRunner { exe, _ in
        if exe == "/usr/bin/codesign", !valid.value { return ProcessResult(exitCode: 1, stdout: "", stderr: "bad signature") }
        return nil
    }
    let tool = XcodesCompatibilityActions(runner: runner)
    let dest = c.xcodeRoot + "/Xcode 27.app"
    _ = try tool.adopt(source, config: c, dryRun: true)
    #expect(!FileManager.default.fileExists(atPath: dest))
    #expect(throws: CommandError.self) { try tool.adopt(source, config: c, dryRun: false) }
    valid.update { $0 = true }
    _ = try tool.adopt(source, config: c, dryRun: false)
    #expect(FileManager.default.fileExists(atPath: source) && FileManager.default.fileExists(atPath: dest))
    // Again finds the same copy and keeps both.
    _ = try tool.adopt(source, config: c, dryRun: false)
    #expect(FileManager.default.fileExists(atPath: source) && FileManager.default.fileExists(atPath: dest))
    #expect(runner.commands.filter { $0.contains("codesign") }.count >= 3)
}

@Test func phaseSevenReadOnlyRuntimeProfilesAndExplicitOverrides() throws {
    let c = try sevenConfig()
    let mounts = Components.mounts(ids: ["runtime-image"], config: c)
    for (kind, args) in [(WrapperKind.simctl, ["list","runtimes"]), (.xcrun, ["simctl","list","runtimes"])] {
        let plan = WrapperRunner.plan(kind, arguments: args, config: c, environment: [:], mounts: mounts) { c }
        guard case .exec(_, let command, _, _) = plan else { Issue.record("missing simctl plan"); continue }
        #expect(command == ["simctl","--profiles",c.imageProfiles,"list","runtimes"])
    }
    let override = ["--profiles","/other","list","runtimes"]
    let plan = WrapperRunner.plan(.simctl, arguments: override, config: c, environment: [:], mounts: mounts) { c }
    #expect(plan == .exec(executable: "/usr/bin/xcrun", arguments: ["simctl"] + override, environment: [:], warning: nil))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func phaseSevenRealImageReadOnlyRuntimeSleepAndWake() throws {
    let c = try sevenConfig()
    let fm = FileManager.default
    let mount = try #require(Components.mounts(ids: ["runtime-image"], config: c).first)
    let fixture = try engineTemporaryDirectory()
    let bundle = fixture + "/Library/Developer/CoreSimulator/Profiles/Runtimes/Fixture.simruntime"
    try fm.createDirectory(atPath: bundle, withIntermediateDirectories: true)
    try "fixture".write(toFile: bundle + "/marker", atomically: true, encoding: .utf8)
    try fm.createDirectory(atPath: c.runtimeInstallers, withIntermediateDirectories: true)
    let result = try SystemCommandRunner().run("/usr/bin/hdiutil",
        arguments: ["create","-fs","APFS","-format","UDZO","-srcfolder",fixture,mount.imagePath])
    try #require(result.succeeded, "\(result.stderr)")
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    defer {
        if (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false,
        dryRun: false, components: ComponentRequest(profile: .yolo, only: ["runtime-image"]))
    let marker = c.imageProfiles + "/Runtimes/Fixture.simruntime/marker"
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "fixture")
    #expect(throws: (any Error).self) { try "change".write(toFile: marker, atomically: false, encoding: .utf8) }
    let syncer = RecordingSyncer()
    let agent = AgentLifecycle(config: c, actions: actions, flusher: MountFlusher(syncer: syncer))
    try agent.sleep(deadline: .now + .seconds(60)) // Parallel disk tests can be slow.
    #expect(!syncer.synced.contains(mount.mountPoint))
    #expect(try actions.state.attachments().attachments(of: mount.imagePath).isEmpty)
    try agent.wake()
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "fixture")
    _ = try actions.uninstall(config: c, scope: .user, unload: false, dryRun: false)
    #expect(fm.fileExists(atPath: mount.imagePath))
}

@Test func phaseSevenSettingsRefuseLinkedShellAndKeepIndependentEdits() throws {
    let c = try sevenConfig()
    let fm = FileManager.default
    let rc = c.home + "/.zshrc"
    let other = c.home + "/other"
    try "keep".write(toFile: other, atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: rc, withDestinationPath: other)
    let runner = EngineRunner()
    let settings = XcodesSettings(config: c, runner: runner)
    #expect(throws: CommandError.self) { try settings.configure(shell: true, app: false, dryRun: false) }
    #expect(try String(contentsOfFile: other, encoding: .utf8) == "keep")
    #expect(!runner.commands.contains { $0.contains("setenv") })
}

@Test func phaseSevenMissingDiskCanNeverFallBackToInternalDownloads() throws {
    let c = try sevenConfig()
    try FileManager.default.moveItem(atPath: c.root, toPath: c.root + ".offline")
    let tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: [:])
    for runtime in [false,true] {
        let error = #expect(throws: CommandError.self) { try tool.download("27", config: c, runtime: runtime, dryRun: false) }
        #expect(error?.message.contains("SSD") == true)
    }
    #expect(!FileManager.default.fileExists(atPath: c.root))
}

@Test func phaseSevenKeepCustomRuntimeWhenDeviceSelectionIsExplicit() throws {
    let config = try sevenConfig()
    let mounts = Components.mounts(ids: ["runtime-image"], config: config)
    let plan = WrapperRunner.plan(.xcrun, arguments: ["--sdk","iphonesimulator","simctl","--set","/tmp/test","boot","A"],
                                  config: config, environment: [:], mounts: mounts) { config }
    guard case .exec(_,let args,_,_) = plan else { Issue.record("unexpected refusal"); return }
    #expect(args == ["--sdk","iphonesimulator","simctl","--profiles",config.imageProfiles,"--set","/tmp/test","boot","A"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func phaseSevenRealImageWritableRuntimeAndXcodeStorage() throws {
    let c = try sevenConfig()
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mounts = Components.mounts(ids: ["runtimes","xcode-apps"], config: c)
    defer {
        for mount in mounts.detachOrder where (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false,
        dryRun: false, components: ComponentRequest(profile: .yolo, only: ["runtimes","xcode-apps"]))
    let fixture = try engineTemporaryDirectory() + "/Sample.simruntime"
    try FileManager.default.createDirectory(atPath: fixture, withIntermediateDirectories: false)
    try "external".write(toFile: fixture + "/marker", atomically: true, encoding: .utf8)
    let tool = XcodesCompatibilityActions()
    _ = try tool.importRuntime(fixture, config: c, dryRun: false)
    #expect(throws: CommandError.self) { try tool.importRuntime(fixture, config: c, dryRun: false) }
    let marker = c.userProfiles + "/Runtimes/Sample.simruntime/marker"
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "external")
    #expect(try c.appsDirectory() == c.appMount)
    try "image".write(toFile: c.appMount + "/marker", atomically: true, encoding: .utf8)
    for mount in mounts.detachOrder { _ = try actions.unmount(managedMount: mount, dryRun: false, unlock: false) }
    #expect(throws: CommandError.self) { try tool.importRuntime(fixture, config: c, dryRun: false) }
    #expect(throws: CommandError.self) { try tool.download("27", config: c, runtime: false, dryRun: true) }
    _ = try actions.reconcile(config: c, dryRun: false)
    #expect(try String(contentsOfFile: c.appMount + "/marker", encoding: .utf8) == "image")
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "external")
    _ = try actions.uninstall(config: c, scope: .user, unload: false, dryRun: false)
}

/// The build is not in the name of a runtime: a beta and the final version have the same one.
private func writeBuild(_ build: String, in bundle: String) throws {
    let folder = bundle + "/Contents/Resources/RuntimeRoot/System/Library/CoreServices"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build], format: .xml, options: 0)
        .write(to: URL(fileURLWithPath: folder + "/SystemVersion.plist"))
}

/// An image like Apple's: a normal user cannot read a part of it while macOS shows its real owner.
private func protectedRuntimeImage(in folder: String, megabytes: Int = 0) throws -> String {
    let runner = SystemCommandRunner()
    @discardableResult func run(_ tool: String, _ arguments: String...) throws -> String {
        let result = try runner.run(tool, arguments: arguments)
        try #require(result.succeeded, "\(arguments): \(result.stderr)")
        return result.stdout
    }
    let raw = folder + "/raw.dmg", mount = folder + "/mount"
    try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
    try run("/usr/bin/hdiutil", "create", "-size", "\(60 + 3 * megabytes)m", "-type", "UDIF", "-layout", "NONE", raw)
    let device = try #require(try run("/usr/bin/hdiutil", "attach", "-nomount", raw).split { $0.isWhitespace }.first.map(String.init))
    try run("/sbin/newfs_apfs", "-U", "0", "-G", "0", "-v", "Apple", device)
    try detachImage(device)
    try run("/usr/bin/hdiutil", "attach", raw, "-owners", "off", "-nobrowse", "-mountpoint", mount)
    for name in ["iOS 26.5", "iOS 18.6"] {
        let bundle = mount + "/Library/Developer/CoreSimulator/Profiles/Runtimes/\(name).simruntime"
        try FileManager.default.createDirectory(atPath: bundle, withIntermediateDirectories: true)
        try name.write(toFile: bundle + "/marker", atomically: true, encoding: .utf8)
        try writeBuild("23F1", in: bundle)
        for number in 0..<megabytes {
            var part = Data(count: 1 << 20)
            part.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
            try part.write(to: URL(fileURLWithPath: bundle + "/part\(number)"))
        }
    }
    try #require(chmod(mount, 0o700) == 0)
    try detachImage(mount)
    let image = folder + "/Apple.dmg"
    try run("/usr/bin/hdiutil", "convert", raw, "-format", "UDZO", "-o", image)
    // Otherwise this test would show nothing.
    try run("/usr/bin/hdiutil", "attach", image, "-owners", "on", "-readonly", "-nobrowse", "-mountpoint", mount)
    let isProtected = access(mount, R_OK) != 0
    try detachImage(mount)
    try #require(isProtected)
    return image
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func applesImageIsUnpackedIntoTheRuntimesSparsebundle() throws {
    let c = try sevenConfig()
    let fm = FileManager.default
    let image = try protectedRuntimeImage(in: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["runtimes"], config: c).first)
    defer {
        if (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false,
        dryRun: false, components: ComponentRequest(profile: .yolo, only: ["runtimes"]))
    var tool = XcodesCompatibilityActions()
    let plan = try tool.importRuntime(image, config: c, dryRun: true)
    #expect(plan.contains { $0.hasPrefix("Not checked yet: ") }, "\(plan)")
    // The disk can have room while the sparsebundle on it has none.
    tool.freeBytes = { $0 == mount.mountPoint ? 1 << 20 : .max }
    let full = #expect(throws: CommandError.self) { try tool.importRuntime(image, config: c, dryRun: false) }
    #expect(full?.exitCode == 73 && full?.message.contains(mount.mountPoint) == true, "\(full?.message ?? "")")
    #expect(try StorageTransfer.entries(mount.mountPoint, image: true).isEmpty)
    tool.freeBytes = SpaceReserve.volumeFreeBytes
    // A folder of downloads can be a link to the disk. macOS lists the image by its real path.
    let link = try engineTemporaryDirectory() + "/Downloads"
    try fm.createSymbolicLink(atPath: link, withDestinationPath: (image as NSString).deletingLastPathComponent)
    _ = try tool.importRuntime(link + "/Apple.dmg", config: c, dryRun: false)
    #expect(try actions.state.attachments().attachments(of: image).isEmpty)
    for name in ["iOS 26.5", "iOS 18.6"] {
        #expect(try String(contentsOfFile: mount.mountPoint + "/\(name).simruntime/marker", encoding: .utf8) == name)
    }
    #expect(try actions.state.attachments().attachments(of: image).isEmpty)
    let again = #expect(throws: CommandError.self) { try tool.importRuntime(image, config: c, dryRun: false) }
    #expect(again?.message.contains("already") == true, "\(again?.message ?? "")")
    #expect(try actions.state.attachments().attachments(of: image).isEmpty)
    #expect(!fm.fileExists(atPath: c.runtimeInstallers + "/Runtime.dmg"))

    let old = mount.mountPoint + "/iOS 26.5.simruntime"
    try writeBuild("23F0", in: old)
    let other = #expect(throws: CommandError.self) { try tool.importRuntime(image, config: c, dryRun: false) }
    #expect(other?.message.contains("23F0") == true && other?.message.contains("23F1") == true && other?.message.contains(old) == true, "\(other?.message ?? "")")
    try fm.removeItem(atPath: old)
    let last = try tool.importRuntime(image, config: c, dryRun: false)
    #expect(last.contains("Copied iOS 26.5.simruntime") && last.contains { $0.hasPrefix("Already there: iOS 18.6") }, "\(last)")
}

/// An import that was killed can leave the image open, with a program that still reads it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func theLeftoverOfAKilledImportIsClosedAlsoWhenItIsBusy() throws {
    let c = try sevenConfig()
    let image = try protectedRuntimeImage(in: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["runtimes"], config: c).first)
    defer { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false,
        dryRun: false, components: ComponentRequest(profile: .yolo, only: ["runtimes"]))
    let left = try engineTemporaryDirectory() + "/macos-offload-runtime-left"
    try FileManager.default.createDirectory(atPath: left, withIntermediateDirectories: false)
    try DiskImageTool(runner: SystemCommandRunner()).attach(imagePath: image, mountPoint: left, readOnly: true, owners: false) { false }
    let marker = left + "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/marker"
    let reader = try #require(FileHandle(forReadingAtPath: marker))
    defer { try? reader.close() }
    _ = try XcodesCompatibilityActions().importRuntime(image, config: c, dryRun: false)
    #expect(try actions.state.attachments().attachments(of: image).isEmpty)
}

@Test func aStoppedImportStillNamesTheCopyThatItCouldNotRemove() {
    let lost = CommandError("disk gone\nAn unfinished copy may remain at /x. Delete it when the disk is back.", exitCode: 74)
    let error = XcodesCompatibilityActions.stopped(SIGINT, after: lost)
    #expect(error.exitCode == 130 && error.message.contains("stopped") && error.message.contains("may remain at /x"))
    #expect(!XcodesCompatibilityActions.stopped(SIGINT, after: CommandError("busy")).message.contains("busy"))
}

/// Otherwise the image would stay open and keep the disk from being ejected.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"), arguments: [SIGINT, SIGTERM], [false, true])
func anImportThatIsStoppedLeavesNothingOpenAndCanStartAgain(_ signal: Int32, _ isImpatient: Bool) throws {
    let c = try sevenConfig()
    let image = try protectedRuntimeImage(in: try engineTemporaryDirectory(), megabytes: 250)
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["runtimes"], config: c).first)
    defer { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false,
        dryRun: false, components: ComponentRequest(profile: .yolo, only: ["runtimes"]))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try #require(builtTool()))
    process.arguments = ["xcodes", "runtime-import", image, "--root", c.root, "--home", c.home]
    let errors = Pipe()
    process.standardError = errors
    try process.run()
    func names() throws -> Set<String> { try StorageTransfer.entries(mount.mountPoint, image: true) }
    let deadline = Date().addingTimeInterval(60)
    while process.isRunning, Date() < deadline, try names().isEmpty { usleep(5000) }
    try #require(process.isRunning, "the copy ended before the signal")
    kill(process.processIdentifier, signal)
    while isImpatient, process.isRunning { usleep(10_000); kill(process.processIdentifier, signal) }
    process.waitUntilExit()
    let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(text.contains("Stopping") && !text.contains("Warning"), "\(text)")
    // The last one can come when everything is closed and the program is about to end.
    if !isImpatient {
        #expect(process.terminationReason == .exit && process.terminationStatus == 128 + signal, "\(text)")
        #expect(text.contains("stopped"), "\(text)")
    }
    #expect(try actions.state.attachments().attachments(of: image).isEmpty)
    #expect(try names().filter { $0.hasPrefix(".runtime-") }.isEmpty)
    _ = try XcodesCompatibilityActions().importRuntime(image, config: c, dryRun: false)
    #expect(try names().filter { $0.hasSuffix(".simruntime") }.count == 2)
}

@Test func phaseSevenReadOnlyInstallerImportRetainsOriginalAndRefusesLinks() throws {
    let c = try sevenConfig()
    let source = c.home + "/fixture.dmg"
    try "image".write(toFile: source, atomically: true, encoding: .utf8)
    let tool = XcodesCompatibilityActions(runner: EngineRunner())
    let link = c.home + "/link.dmg"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: source)
    #expect(throws: CommandError.self) { try tool.importRuntime(link, config: c, dryRun: false) }
    _ = try tool.importRuntime(source, config: c, dryRun: true)
    #expect(!FileManager.default.fileExists(atPath: c.runtimeInstallers))
    _ = try tool.importRuntime(source, config: c, dryRun: false)
    #expect(FileManager.default.contentsEqual(atPath: source, andPath: c.runtimeInstallers + "/Runtime.dmg"))
    #expect(throws: CommandError.self) { try tool.importRuntime(source, config: c, dryRun: false) }
}

@Test func phaseSevenPerCommandSelectionNeverChangesGlobalTools() throws {
    let c = try sevenConfig()
    let app = c.xcodeRoot + "/Xcode 27.app"
    try FileManager.default.createDirectory(atPath: app + "/Contents/Developer", withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27", "CFBundleVersion": "27000"]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
    let prior = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
    let runner = EngineRunner()
    let output = c.home + "/selection"
    let command = ["/bin/sh","-c",#"printf '%s' "$DEVELOPER_DIR" > "$1""#,"test",output]
    try XcodesCompatibilityActions(runner: runner).run("Xcode 27.app", command: command, config: c)
    #expect(try String(contentsOfFile: output, encoding: .utf8) == app + "/Contents/Developer")
    #expect(ProcessInfo.processInfo.environment["DEVELOPER_DIR"] == prior)
    #expect(!runner.commands.contains { $0.contains("xcode-select") })
}

@Test func phaseSevenDoctorAndSimulatorUseReadOnlyRuntimeProfiles() throws {
    let c = try sevenConfig()
    let saved = MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ["runtime-image"])
    try MountLifecycleFiles.write(configuration: saved, config: c, fileManager: .default)
    let runner = EngineRunner()
    _ = XcodesCompatibilityActions(runner: runner).doctor(config: c, requireXcodes: false, strict: false)
    #expect(runner.commands.contains { $0.contains("simctl --profiles \(c.imageProfiles) list runtimes") })
}

@Test func phaseSevenFailedProfileDoesNotReplacePartialShellSettings() throws {
    let c = try sevenConfig()
    let fm = FileManager.default
    let rc = c.home + "/.zshrc"
    try "existing\n".write(toFile: rc, atomically: true, encoding: .utf8)
    let runner = EngineRunner { exe, args in
        if exe == "/usr/bin/defaults", args.first == "export" {
            return ProcessResult(exitCode: 0, stdout: "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>", stderr: "")
        }
        if exe == "/usr/bin/defaults", args.first == "write" {
            return ProcessResult(exitCode: 1, stdout: "", stderr: "write failed")
        }
        return nil
    }
    let settings = XcodesSettings(config: c, runner: runner)
    _ = try settings.configure(shell: false, app: false, dryRun: false)
    #expect(throws: CommandError.self) { try settings.configure(shell: true, app: true, dryRun: false) }
    #expect(try String(contentsOfFile: rc, encoding: .utf8) == "existing\n")
    #expect(fm.fileExists(atPath: c.applicationSupportDirectory + "/xcodes-settings.json"))
}

@Test func phaseSevenInternalCommandLineToolsAreHealthyWithManagedXcode() throws {
    let c = try sevenConfig()
    let runner = EngineRunner { exe, _ in
        if exe == "/usr/bin/xcode-select" {
            return ProcessResult(exitCode: 0, stdout: "/Library/Developer/CommandLineTools\n", stderr: "")
        }
        return nil
    }
    let checks = XcodesCompatibilityActions(runner: runner).doctor(config: c, requireXcodes: false, strict: true).checks
    #expect(checks.contains { $0.label.contains("xcode-select") && $0.status == .pass })
}

@Test func phaseSevenAdoptionDoesNotTrashTheSelectedXcode() throws {
    let c = try sevenConfig()
    let app = c.home + "/Xcode.app"
    try FileManager.default.createDirectory(atPath: app + "/Contents/Developer", withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27", "CFBundleVersion": "27000"]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
    let runner = EngineRunner { exe, _ in
        if exe == "/usr/bin/xcode-select" {
            return ProcessResult(exitCode: 0, stdout: app + "/Contents/Developer\n", stderr: "")
        }
        return nil
    }
    _ = try XcodesCompatibilityActions(runner: runner).adopt(app, config: c, dryRun: false) { _ in
        Issue.record("should not offer to remove the selected Xcode")
        return false
    }
    #expect(FileManager.default.fileExists(atPath: app))
}
