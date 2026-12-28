import Foundation
import Testing
@testable import MacOSOffloadCore

private let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
private let diskAway = CommandError("configured external root is not available: /Volumes/X", exitCode: 69)

// MARK: - classification

@Test func simctlListLooksPastItsFlagsAndHelpFormsPassThrough() {
    for arguments in [
        ["list", "-j", "runtimes"], ["list", "--json", "devicetypes"], ["list", "-v", "runtimes"],
        ["list", "runtimes", "-j"], ["-h"], ["--help"], ["--version"]
    ] as [[String]] {
        #expect(ShimPolicy.simctl(arguments, config: config) == .passThrough, "\(arguments)")
    }
    for arguments in [["list", "-j"], ["list", "-j", "devices"], ["list", "--json", "pairs"], ["list", "-v"]] as [[String]] {
        #expect(ShimPolicy.simctl(arguments, config: config) == .requiresStorage, "\(arguments)")
    }
}

@Test func xcrunQueriesWithOneDashPassThrough() {
    for arguments in [
        ["-find", "clang"], ["-sdk", "iphoneos", "-find", "xcodebuild"], ["-find", "simctl"],
        ["-show-sdk-path"], ["-sdk", "macosx", "-show-sdk-version"], ["-version"], ["-help"]
    ] as [[String]] {
        #expect(ShimPolicy.xcrun(arguments, config: config) == .passThrough, "\(arguments)")
    }
}

@Test func toolsRunThroughXcrunAreNeverTouched() {
    // A compiler does not use a managed folder. A warning on its stderr breaks configure
    // scripts, and a mount check before every compiler call is wasted time.
    for arguments in [
        ["clang", "-c", "a.c"], ["-sdk", "iphoneos", "clang", "--version"], ["swift", "--version"],
        ["notarytool", "submit", "A.zip"], ["devicectl", "list", "devices"], ["--run", "lipo", "-info", "a"]
    ] as [[String]] {
        #expect(ShimPolicy.xcrun(arguments, config: config) == .passThrough, "\(arguments)")
        let plan = WrapperRunner.plan(.xcrun, arguments: arguments, config: config, environment: [:]) {
            Issue.record("\(arguments) must not prepare the disk")
            return config
        }
        #expect(plan == .exec(executable: "/usr/bin/xcrun", arguments: arguments, environment: [:], warning: nil))
    }
}

@Test func xcodebuildModesThatAreNotBuildsAreNotRefused() {
    #expect(ShimPolicy.xcodebuild(["-prepareDeviceSupport", "-platform", "iOS", "-osVersion", "26.2"], config: config) == .passThrough)
    #expect(ShimPolicy.xcodebuild(["-project", "A.xcodeproj", "-convert-project", "xcode16"], config: config) == .passThrough)
    #expect(ShimPolicy.xcodebuild(["-showBuildSettingsForIndex", "-scheme", "App"], config: config) == .prefersStorage)
}

@Test func aValueThatLooksLikeAnActionOrAFlagIsNotOne() {
    // A scheme that is called "archive" does not make the command an archive.
    #expect(ShimPolicy.xcodebuild(["-scheme", "archive", "-derivedDataPath", "/tmp/dd", "build"], config: config) == .prefersStorage)
    #expect(ShimPolicy.xcodebuild(["-target", "archive", "-configuration", "archive", "-derivedDataPath", "/tmp/dd"], config: config) == .prefersStorage)
    // A configuration that is called "-list" does not make a build a query.
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "-configuration", "-list", "build"], config: config) == .requiresStorage)
    #expect(ShimPolicy.xcodebuild(["-scheme", "-version", "build"], config: config) == .requiresStorage)
    // The real action is still seen.
    #expect(ShimPolicy.xcodebuild(["-scheme", "archive", "-derivedDataPath", "/tmp/dd", "archive"], config: config) == .requiresStorage)
}

@Test func aSimulatorDestinationNeedsTheDiskWhereverTheBuildDataGoes() {
    let simulator = ["test", "-scheme", "App", "-derivedDataPath", "/tmp/dd", "-destination", "platform=iOS Simulator,name=iPhone 16"]
    #expect(ShimPolicy.xcodebuild(simulator, config: config) == .requiresStorage)
    let generic = ["build", "-scheme", "App", "-derivedDataPath", "/tmp/dd", "-destination", "generic/platform=watchOS Simulator"]
    #expect(ShimPolicy.xcodebuild(generic, config: config) == .requiresStorage)
    let mac = ["test", "-scheme", "App", "-derivedDataPath", "/tmp/dd", "-destination", "platform=macOS"]
    #expect(ShimPolicy.xcodebuild(mac, config: config) == .prefersStorage)
}

// MARK: - the plan

@Test func thePackageFolderIsAddedToEveryCommandThatResolvesPackages() {
    let cache = ["-clonedSourcePackagesDirPath", config.packageCache]
    func arguments(_ kind: WrapperKind, _ arguments: [String]) -> [String] {
        guard case .exec(_, let result, _, _) = WrapperRunner.plan(kind, arguments: arguments, config: config, environment: [:], prepare: { config }) else {
            Issue.record("expected exec for \(arguments)")
            return []
        }
        return result
    }

    // A build that keeps its own DerivedData still shares the packages.
    #expect(arguments(.xcodebuild, ["-scheme", "App", "-derivedDataPath", "/tmp/dd", "build"]) == cache + ["-scheme", "App", "-derivedDataPath", "/tmp/dd", "build"])
    #expect(arguments(.xcodebuild, ["-showBuildSettings", "-scheme", "App"]) == cache + ["-showBuildSettings", "-scheme", "App"])
    #expect(arguments(.xcodebuild, ["-resolvePackageDependencies"]) == cache + ["-resolvePackageDependencies"])
    // The same build through xcrun gets the same folder, after the tool name.
    #expect(arguments(.xcrun, ["--sdk", "iphoneos", "xcodebuild", "-scheme", "App"]) == ["--sdk", "iphoneos", "xcodebuild"] + cache + ["-scheme", "App"])
    // Commands that resolve nothing are left exactly as typed.
    #expect(arguments(.xcodebuild, ["-list"]) == cache + ["-list"])
    // An export loads no project, so it is left exactly as typed.
    let export = ["-exportArchive", "-archivePath", "/tmp/A.xcarchive", "-exportPath", "/tmp/o"]
    #expect(arguments(.xcodebuild, export) == export)
    // And the user's own folder always wins.
    #expect(arguments(.xcrun, ["xcodebuild", "-clonedSourcePackagesDirPath", "/tmp/p", "build"]) == ["xcodebuild", "-clonedSourcePackagesDirPath", "/tmp/p", "build"])
}

@Test func xcodebuildOutputStaysLiveWhenItIsPiped() {
    let ready = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App"], config: config, environment: [:]) { config }
    let away = WrapperRunner.plan(.xcodebuild, arguments: ["-list"], config: config, environment: [:]) { throw diskAway }
    let own = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App"], config: config, environment: ["NSUnbufferedIO": "NO"]) { config }
    let version = WrapperRunner.plan(.xcodebuild, arguments: ["-version"], config: config, environment: [:]) { config }
    for (plan, expected) in [(ready, "YES"), (away, "YES"), (own, nil), (version, nil)] as [(WrapperPlan, String?)] {
        guard case .exec(_, _, let environment, _) = plan else {
            Issue.record("expected exec, got \(plan)")
            continue
        }
        #expect(environment["NSUnbufferedIO"] == expected)
    }
}

@Test func anArchiveRefusalNamesTheArchivePath() {
    let plan = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App", "-derivedDataPath", "/tmp/dd", "archive"], config: config, environment: [:]) { throw diskAway }
    guard case .refuse(let message, _) = plan else {
        Issue.record("expected refuse, got \(plan)")
        return
    }
    #expect(message.contains("-archivePath"))

    let build = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App", "build"], config: config, environment: [:]) { throw diskAway }
    guard case .refuse(let buildMessage, _) = build else {
        Issue.record("expected refuse, got \(build)")
        return
    }
    #expect(!buildMessage.contains("-archivePath"))
}

@Test func aSimulatorBuildRefusalDoesNotSuggestMovingDerivedData() {
    let arguments = ["test", "-scheme", "App", "-derivedDataPath", "/tmp/dd", "-destination", "platform=iOS Simulator,name=iPhone 16"]
    let plan = WrapperRunner.plan(.xcodebuild, arguments: arguments, config: config, environment: [:]) { throw diskAway }
    guard case .refuse(let message, _) = plan else {
        Issue.record("expected refuse, got \(plan)")
        return
    }
    #expect(message.contains("simulator"))
    #expect(!message.contains("xcodebuild -derivedDataPath /path/on/this/Mac"))
}

@Test func aFailureThatIsNotAMissingDiskIsNotBlamedOnTheDisk() {
    for kind in [WrapperKind.simctl, .xcodebuild] {
        let plan = WrapperRunner.plan(kind, arguments: kind == .simctl ? ["list"] : ["build"], config: config, environment: [:]) {
            throw CommandError("timed out waiting for mount lifecycle lock: /x/mounts.lock", exitCode: 75)
        }
        guard case .refuse(let message, let exitCode) = plan else {
            Issue.record("expected refuse, got \(plan)")
            continue
        }
        #expect(exitCode == 75)
        #expect(message.contains("timed out waiting for mount lifecycle lock"))
        #expect(!message.contains("Connect the disk"))
        #expect(message.contains("macos-offload mounts status"))
        #expect(message.contains("MACOS_OFFLOAD_SHIM_BYPASS=1"))
    }
    // An error that is not ours (a damaged mounts.json) still gives a usable exit code.
    struct Other: Error {}
    guard case .refuse(_, let exitCode) = WrapperRunner.plan(.simctl, arguments: ["list"], config: config, environment: [:], prepare: { throw Other() }) else {
        Issue.record("expected refuse")
        return
    }
    #expect(exitCode == 70)
}

@Test func aDryRunChangesNothingAndTakesNoLock() throws {
    let root = try reviewTemporaryDirectory()
    let home = try reviewTemporaryDirectory()
    let config = StorageConfig(root: root, home: home)
    let runner = ReviewRecordingRunner()

    let plan = WrapperRunner(runner: runner).plan(.xcodebuild, arguments: ["-scheme", "App"], config: config, dryRun: true)

    #expect(plan == .exec(
        executable: "/usr/bin/xcodebuild",
        arguments: ["-clonedSourcePackagesDirPath", config.packageCache, "-scheme", "App"],
        environment: ["TMPDIR": "\(config.tmp)/", "NSUnbufferedIO": "YES"],
        warning: nil
    ))
    #expect(runner.calls.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: config.applicationSupportDirectory))
    #expect(!FileManager.default.fileExists(atPath: config.tmp))
    #expect(try FileManager.default.contentsOfDirectory(atPath: home).isEmpty)

    // Without the disk the dry run shows the refusal the real run would give.
    let gone = StorageConfig(root: "\(root)/not-there", home: home)
    try saveInstall(gone)
    let before = try FileManager.default.subpathsOfDirectory(atPath: home)
    guard case .refuse(let message, let exitCode) = WrapperRunner(runner: runner).plan(.xcodebuild, arguments: ["-scheme", "App"], config: gone, dryRun: true) else {
        Issue.record("expected refuse")
        return
    }
    #expect(exitCode == 69)
    #expect(message.contains("configured external root is not available"))
    #expect(try FileManager.default.subpathsOfDirectory(atPath: home) == before)
}

/// The record of an install whose disk is away. Without one the shims run the real tool.
private func saveInstall(_ config: StorageConfig) throws {
    try MountLifecycleFiles.write(
        configuration: MountConfiguration(rootPath: config.root, volumeUUID: "local:away", components: ["devices", "derived-data", "archives"]),
        config: config, fileManager: .default)
}

// MARK: - doctor

@Test func doctorFailsAShimWhoseToolIsGone() throws {
    let root = try reviewTemporaryDirectory()
    let home = try reviewTemporaryDirectory()
    let config = StorageConfig(root: root, home: home)
    let tool = "\(root)/bin dir/macos-offload"
    try FileManager.default.createDirectory(atPath: "\(root)/bin dir", withIntermediateDirectories: true)
    try "#!/bin/sh\n".write(toFile: tool, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
    _ = try StorageActions(runner: ReviewRecordingRunner()).installShims(config: config, toolPath: tool, dryRun: false)

    func shimChecks() -> [DoctorCheck] {
        Doctor(runner: ReviewRecordingRunner()).run(config: config, requireShims: true, validateSimctl: false)
            .checks.filter { $0.label.contains("wrapper") }
    }
    #expect(shimChecks().count == 6)
    #expect(shimChecks().allSatisfy { $0.status == .pass })

    try FileManager.default.removeItem(atPath: tool)
    let broken = shimChecks().filter { $0.status == .fail }
    #expect(broken.count == 3)
    #expect(broken.allSatisfy { $0.detail?.contains(tool) == true && $0.detail?.contains("install-shims") == true })
}

@Test func theToolPathIsReadBackFromAShim() {
    for tool in ["/opt/homebrew/bin/macos-offload", "/Volumes/My Disk/it's here/macos-offload"] {
        for shim in ShimTemplates.renderAll(config: config, toolPath: tool) {
            #expect(ShimTemplates.toolPath(inShim: shim.body) == tool, "\(shim.name)")
        }
    }
    #expect(ShimTemplates.toolPath(inShim: "#!/bin/zsh\nexec /x wrap-xcrun \"$@\"\n") == nil)
}

// MARK: - the shim scripts, really run

/// Runs a generated shim with a stand-in for the tool that prints what it was given.
@Test func theShimsPassEveryArgumentIntactEvenWithSpacesAndQuotes() throws {
    let base = try reviewTemporaryDirectory()
    let tool = "\(base)/tool dir/macos offload"
    let config = StorageConfig(root: "\(base)/Volumes/External Xcode 1", home: "\(base)/home of 'me'")
    try FileManager.default.createDirectory(atPath: "\(base)/tool dir", withIntermediateDirectories: true)
    try "#!/bin/sh\nfor a in \"$@\"; do printf '<%s>' \"$a\"; done\nexit 7\n".write(toFile: tool, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)

    let expectations: [(String, [String], String)] = [
        ("xcrun", ["--sdk", "iphone os", "clang", "a b.c", "", "it's"], "<wrap-xcrun>"),
        ("xcrun", ["simctl", "boot", "My Phone"], "<wrap-simctl>"),
        ("simctl", ["boot", "My Phone", "$HOME", "*"], "<wrap-simctl>"),
        ("xcodebuild", ["-scheme", "My App", "OTHER_SWIFT_FLAGS=-D A -D B"], "<wrap-xcodebuild>")
    ]
    for (name, arguments, command) in expectations {
        let shim = try #require(ShimTemplates.renderAll(config: config, toolPath: tool).first { $0.name == name })
        let result = try runShim(shim, in: base, arguments: arguments)
        let passed = name == "xcrun" && arguments.first == "simctl" ? Array(arguments.dropFirst()) : arguments
        let expected = command + "<--root><\(config.root)><--home><\(config.home)>" + passed.map { "<\($0)>" }.joined()
        #expect(result.stdout == expected, "\(name) \(arguments)")
        #expect(result.exitCode == 7, "the exit code of the tool is the exit code of the shim")
    }
}

@Test func aShimWithoutItsToolRunsTheRealCommand() throws {
    let base = try reviewTemporaryDirectory()
    let config = StorageConfig(root: "\(base)/root", home: "\(base)/home")
    let shims = ShimTemplates.renderAll(config: config, toolPath: "\(base)/gone/macos-offload")

    let xcrun = try runShim(try #require(shims.first { $0.name == "xcrun" }), in: base, arguments: ["--version"])
    #expect(xcrun.exitCode == 0)
    #expect(xcrun.stdout.contains("xcrun version"))

    let simctl = try runShim(try #require(shims.first { $0.name == "simctl" }), in: base, arguments: ["help"])
    #expect(simctl.exitCode == 0)
    #expect((simctl.stdout + simctl.stderr).contains("simctl"))

    let xcodebuild = try runShim(try #require(shims.first { $0.name == "xcodebuild" }), in: base, arguments: ["-version"])
    #expect(xcodebuild.exitCode == 0)
    #expect(xcodebuild.stdout.contains("Xcode") || xcodebuild.stderr.contains("xcode-select"))
}

// MARK: - the wrapper commands of the built tool, really run

/// Uses the tool that `swift build` put next to the tests. Temporary root and home only.
@Test func theBuiltToolPassesInputOutputAndExitCodesThrough() throws {
    let tool = try #require(builtTool(), "macos-offload is not built next to the tests")
    let base = try reviewTemporaryDirectory()
    let home = "\(base)/home"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    let wrap = ["--root", "\(base)/no-disk", "--home", home]
    try saveInstall(StorageConfig(root: "\(base)/no-disk", home: home))

    // Passed through although the disk is away: same output and exit code as the real tool.
    let real = try run("/usr/bin/xcrun", ["--find", "no-such-tool-for-macos-offload"])
    let wrapped = try run(tool, ["wrap-xcrun"] + wrap + ["--find", "no-such-tool-for-macos-offload"])
    #expect(real.exitCode != 0)
    #expect(wrapped.exitCode == real.exitCode)
    #expect(wrapped.stderr == real.stderr)

    let version = try run(tool, ["wrap-xcrun"] + wrap + ["--version"])
    #expect(version.exitCode == 0)
    #expect(version.stdout.contains("xcrun version"))
    #expect(version.stderr.isEmpty)

    // Standard input reaches the real tool.
    let piped = try run(tool, ["wrap-xcrun"] + wrap + ["sed", "s/a/b/g"], input: "banana\n")
    #expect(piped.stdout == "bbnbnb\n")
    #expect(piped.stderr.isEmpty)

    // Refused, with the explanation, and nothing written outside the temporary home.
    let refused = try run(tool, ["wrap-simctl"] + wrap + ["list", "devices"])
    #expect(refused.exitCode == 69)
    #expect(refused.stdout.isEmpty)
    #expect(refused.stderr.contains("simctl was not started"))

    let untouchedHome = "\(base)/home2"
    try FileManager.default.createDirectory(atPath: untouchedHome, withIntermediateDirectories: true)
    try saveInstall(StorageConfig(root: "\(base)/no-disk", home: untouchedHome))
    let before = try FileManager.default.subpathsOfDirectory(atPath: untouchedHome)
    let dryRun = try run(
        tool,
        ["wrap-xcodebuild", "--root", "\(base)/no-disk", "--home", untouchedHome, "-scheme", "App"],
        environment: ["XCODE_SHIM_DRY_RUN": "1"]
    )
    #expect(dryRun.exitCode == 69)
    #expect(dryRun.stderr.contains("xcodebuild was not started"))
    #expect(try FileManager.default.subpathsOfDirectory(atPath: untouchedHome) == before, "a dry run writes nothing")

    // The bypass runs the real tool whatever the state of the disk.
    let bypass = try run(tool, ["wrap-simctl"] + wrap + ["help"], environment: ["MACOS_OFFLOAD_SHIM_BYPASS": "1"])
    #expect(bypass.exitCode == 0)
}

// MARK: - helpers

private struct Output {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

private func runShim(_ shim: ShimTemplate, in directory: String, arguments: [String]) throws -> Output {
    let path = "\(directory)/shim-\(shim.name)-\(UUID().uuidString)"
    try shim.body.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return try run(path, arguments)
}

private func run(_ executable: String, _ arguments: [String], input: String? = nil, environment: [String: String] = [:]) throws -> Output {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    var merged = ProcessInfo.processInfo.environment
    merged["MACOS_OFFLOAD_SHIM_BYPASS"] = nil
    merged["XCODE_SHIM_DRY_RUN"] = nil
    merged["MACOS_OFFLOAD_ROOT"] = nil
    environment.forEach { merged[$0.key] = $0.value }
    process.environment = merged
    let out = Pipe(), err = Pipe(), stdin = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = stdin
    try process.run()
    if let input {
        stdin.fileHandleForWriting.write(Data(input.utf8))
    }
    try stdin.fileHandleForWriting.close()
    let stdout = out.fileHandleForReading.readDataToEndOfFile()
    let stderr = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return Output(
        exitCode: process.terminationStatus,
        stdout: String(decoding: stdout, as: UTF8.self),
        stderr: String(decoding: stderr, as: UTF8.self)
    )
}

/// The products folder holds the test bundle and the executable side by side.
private func builtTool() -> String? {
    var folder = URL(fileURLWithPath: Bundle(for: ReviewRecordingRunner.self).bundlePath)
    for _ in 0..<4 {
        folder = folder.deletingLastPathComponent()
        let candidate = folder.appendingPathComponent("macos-offload").path
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    return nil
}

private final class ReviewRecordingRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        lock.lock()
        recorded.append(([executable] + arguments).joined(separator: " "))
        lock.unlock()
        return ProcessResult(exitCode: 1, stdout: "", stderr: "not available in this test")
    }
}

private func reviewTemporaryDirectory() throws -> String {
    let path = "\(testFolder)macos-offload-review-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

@Test func phaseFourMissingOptionValuesCannotTriggerAFullUninstall() throws {
    let tool = try #require(builtTool())
    let base = try reviewTemporaryDirectory()
    let paths = ["--root", base + "/root", "--home", base + "/home", "--scope", "user", "--dry-run"]
    for command in ["install", "repair", "uninstall"] {
        for option in ["--only", "--except", "--profile", "--only=", "--except=, ", "--except="] {
            let result = try run(tool, ["mounts", command] + paths + [option])
            #expect(result.exitCode == 64, "\(command) \(option) returned \(result.exitCode)")
        }
    }
}

@Test func phaseFiveExistingFilesRequireConsentAndDryRunsAreReadOnly() throws {
    let binary = try #require(builtTool())
    let folder = try reviewTemporaryDirectory()
    let config = StorageConfig(root: folder + "/disk", home: folder + "/home")
    try FileManager.default.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: config.mountArchivesMount, withIntermediateDirectories: true)
    let marker = config.mountArchivesMount + "/marker"
    try "original".write(toFile: marker, atomically: true, encoding: .utf8)
    for command in ["install", "repair"] {
        let options = ["mounts", command, "--scope", "user", "--root", config.root, "--home", config.home, "--only", "archives", "--dry-run"]
        let refused = try run(binary, options)
        #expect(refused.exitCode != 0 && refused.stderr.contains("--migrate") && refused.stderr.contains("--backup-only"))
        for flag in ["--migrate", "--backup-only"] {
            let plan = try run(binary, options + [flag])
            #expect(plan.exitCode == 0, "\(plan.stderr)")
            #expect(plan.stdout.contains("Verify backup"))
            #expect(plan.stdout.contains("Verify migration") == (flag == "--migrate"))
        }
        #expect(try run(binary, options + ["--migrate", "--backup-only"]).exitCode == 64)
    }
    #expect(try String(contentsOfFile: marker, encoding: .utf8) == "original")
    #expect(!FileManager.default.fileExists(atPath: config.applicationSupportDirectory))
    #expect(try FileManager.default.contentsOfDirectory(atPath: config.root).isEmpty)
}

@Test func phaseFiveStorageCommandsRequireAnInstallation() throws {
    let tool = try #require(builtTool())
    let folder = try reviewTemporaryDirectory()
    for name in ["restore", "eject", "recover"] {
        let result = try run(tool, ["mounts", name, "--root", folder, "--home", folder + "/home", "--dry-run"])
        #expect(result.exitCode == 78)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
}

@Test func phase61SleepFlagIsExclusiveToEjectAndRequiresAnInstallation() throws {
    let tool = try #require(builtTool())
    let folder = try reviewTemporaryDirectory()
    let paths = ["--root", folder, "--home", folder + "/home", "--dry-run", "--sleep"]
    for command in [["eject"], ["mounts", "eject"]] {
        let result = try run(tool, command + paths)
        #expect(result.exitCode == 78)
    }
    #expect(try run(tool, ["mounts", "restore"] + paths).exitCode == 64)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
}

@Test func phaseSevenXcodesWrapperUsesExternalStagingAndPropagatesExit() throws {
    let tool = try #require(builtTool())
    let folder = try reviewTemporaryDirectory()
    let root = folder + "/external root"
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    let fake = folder + "/xcodes"
    let script = #"""
    #!/bin/sh
    printf '%s|%s|%s\n' "$*" "$HOME" "$TMPDIR" >> "$LOG"
    if [ "$1" = download ]; then
      [ "$FAIL" != yes ] || exit 47
      touch "$4/Xcode 27.aea"
    else
      exit 37
    fi
    """#
    try script.write(toFile: fake, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)
    // With aria2 only the space at the root counts, not the space on the internal disk.
    try FileManager.default.copyItem(atPath: fake, toPath: folder + "/aria2c")
    let args = ["xcodes","install","27.0","--root",root,"--home",folder + "/home"]
    let log = folder + "/calls"
    var env = ["PATH": folder + ":/usr/bin:/bin", "LOG": log, "FAIL": "yes"]
    if try SpaceReserve.volumeFreeBytes(at: root) < 40 * 1024 * 1024 * 1024 {
        let refusal = try run(tool, args, environment: env)
        #expect(refusal.exitCode == 73)
        #expect(refusal.stderr.contains("insufficient free space"))
        #expect(!FileManager.default.fileExists(atPath: log))
        return
    }
    #expect(try run(tool, args, environment: env).exitCode == 47)
    env["FAIL"] = "no"
    #expect(try run(tool, args, environment: env).exitCode == 37)
    let calls = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n")
    #expect(calls.count == 3)
    #expect(calls.last?.contains("install 27.0 --path ") == true)
    #expect(calls.last?.contains("Xcode 27.aea --directory " + root + "/Xcode") == true)
    #expect(calls.allSatisfy { $0.split(separator: "|").dropFirst().allSatisfy { $0.hasPrefix(root + "/") } })
}

@Test func phaseSevenEnvironmentAndDryRunUseActualExternalDirectory() throws {
    let tool = try #require(builtTool())
    let folder = try reviewTemporaryDirectory()
    let paths = ["--root",folder,"--home",folder + "/TempHome","--dry-run"]
    let result = try run(tool, ["xcodes","env","install"] + paths)
    #expect(result.exitCode == 0)
    #expect(result.stdout.contains(folder + "/Xcode"))
    #expect(!result.stdout.contains("/Applications/Xcodes"))
    let enoughSpace = try SpaceReserve.volumeFreeBytes(at: folder) >= 16 * 1024 * 1024 * 1024
    let bin = try reviewTemporaryDirectory()
    try "#!/bin/sh\n".write(toFile: bin + "/aria2c", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/aria2c")
    let preview = try run(tool, ["xcodes","runtime-download","iOS 27"] + paths, environment: ["PATH": bin + ":/usr/bin:/bin"])
    #expect(preview.exitCode == (enoughSpace ? 0 : 73))
    if !enoughSpace { #expect(preview.stderr.contains("insufficient free space")) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
}

private let standardTools = ["homebrew","cargo","uv","go","pip","swiftpm","bun","gradle"]
private let riskyTools = ["npm","pnpm","uv-python","mise","nvm","android-sdk","android-avd",
                          "playwright","orbstack","ollama","huggingface","docker","colima"]

@Test func phaseEightCatalogueSelectsToolsWithoutMountingHomeFolders() throws {
    let common = try Components.select(.none)
    let all = try Components.select(ComponentRequest(profile: .yolo))
    #expect(common.filter(standardTools.contains) == standardTools)
    #expect(common.allSatisfy { !riskyTools.contains($0) })
    #expect(all.filter(riskyTools.contains) == riskyTools)
    #expect(Components.mounts(ids: standardTools + riskyTools, config: config).isEmpty)
}

@Test(arguments: standardTools + riskyTools)
func phaseEightOfflineNeverStartsChildOrRecreatesStorage(id: String) throws {
    let tool = try #require(builtTool())
    let folder = try reviewTemporaryDirectory()
    let c = StorageConfig(root: folder + "/absent", home: folder + "/Home")
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "lab", components: [id]),
                                  config: c, fileManager: .default)
    let marker = folder + "/ran"
    let output = try run(tool, ["tools","run",id,"--home",c.home,"--root",c.root,"--","/usr/bin/touch",marker])
    #expect(output.exitCode == 69)
    #expect(output.stderr.contains(id) && output.stderr.contains("offline"))
    #expect(!FileManager.default.fileExists(atPath: marker))
    #expect(!FileManager.default.fileExists(atPath: c.root))
}

private func selectedTool(_ ids: [String]) throws -> (String, StorageConfig) {
    let dir = try reviewTemporaryDirectory()
    let c = StorageConfig(root: dir + "/External Disk", home: dir + "/home")
    for id in ids {
        try FileManager.default.createDirectory(atPath: c.root + "/Tools/" + id, withIntermediateDirectories: true)
    }
    // Keep repeated CLI installs from allocating 2 GiB per disposable test.
    try FileManager.default.createDirectory(atPath: c.xcodeRoot, withIntermediateDirectories: true)
    try Data([0]).write(to: URL(fileURLWithPath: c.spaceReservePath))
    let uuid = try MountActions().detectVolume(of: c.root).uuid
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: uuid, components: ids),
                                  config: c, fileManager: .default)
    return (try #require(builtTool()), c)
}

@Test func phaseEightPerCommandEnvironmentAndExit() throws {
    let (tool,c) = try selectedTool(["go","uv","pip","mise","uv-python","android-sdk","android-avd"])
    let opt = ["--root",c.root,"--home",c.home,"--"]
    let plan = try run(tool, ["tools","run","go,uv,pip"] + opt + ["/usr/bin/env"])
    #expect(plan.exitCode == 0)
    for pair in ["GOCACHE=go/build","GOMODCACHE=go/modules","UV_CACHE_DIR=uv","PIP_CACHE_DIR=pip"] {
        #expect(plan.stdout.contains(pair.replacingOccurrences(of: "=", with: "=" + c.root + "/Tools/")))
    }
    let child = try run(tool, ["tools","run","pip"] + opt + ["/bin/sh","-c","exit 43"])
    #expect(child.exitCode == 43)
    let refused = try run(tool, ["tools","run","pip,gradle"] + opt + ["/usr/bin/true"])
    #expect(refused.exitCode == 78)
    let runtimes = try run(tool, ["tools","run","uv-python,mise"] + opt + ["/usr/bin/env"])
    for value in ["MISE_AUTO_INSTALL=false","UV_PYTHON_DOWNLOADS=never"] {
        #expect(runtimes.stdout.contains(value))
    }
    let sdk = try run(tool, ["tools","run","android-sdk,android-avd"] + opt + ["/usr/bin/env"])
    #expect(sdk.stdout.contains("ANDROID_HOME=" + c.root + "/Tools/android-sdk"))
    #expect(sdk.stdout.contains("ANDROID_AVD_HOME=" + c.root + "/Tools/android-avd"))
}

@Test func phaseEightAdoptAndCopyPreserveOriginalAndRejectOverwrites() throws {
    let (tool,c) = try selectedTool(["gradle","pip"])
    let opt = ["--root",c.root,"--home",c.home]
    let existing = c.root + "/existing gradle"
    let source = c.home + "/source"
    for dir in [existing,source] {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "original".write(toFile: dir + "/marker", atomically: true, encoding: .utf8)
    }
    let adopt = ["tools","adopt","gradle",existing] + opt
    #expect(try run(tool, adopt + ["--dry-run"]).exitCode == 0)
    #expect(try run(tool, adopt).exitCode == 0)
    let env = try run(tool, ["tools","run","gradle"] + opt + ["--","/usr/bin/env"])
    #expect(env.stdout.contains("GRADLE_USER_HOME=" + existing))
    #expect(try run(tool, ["tools","adopt","gradle",source] + opt).exitCode != 0)
    let copy = ["tools","import","pip",source] + opt
    #expect(try run(tool, copy).exitCode == 0)
    #expect(try run(tool, copy).exitCode != 0)
    let dest = c.home + "/restored"
    let export = ["tools","export","pip",dest] + opt
    #expect(try run(tool, export).exitCode == 0)
    #expect(try run(tool, export).exitCode != 0)
    for dir in [source,existing,dest] { #expect(try String(contentsOfFile: dir + "/marker", encoding: .utf8) == "original") }
}

@Test func phaseEightTransparentLaunchersFollowSelectionAndUnplug() throws {
    let (tool,c) = try selectedTool(["homebrew","npm"])
    let opt = ["--root",c.root,"--home",c.home,"--scope","user"]
    let bin = c.home + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let env = ["PATH": c.shimDirectory + ":" + bin + ":/usr/bin:/bin", "HOME":c.home,
               "HOMEBREW_CACHE":"local","npm_config_cache":"local"]
    for name in ["brew","npm","npx"] {
        let path = bin + "/" + name
        try "#!/bin/sh\nprintf '%s|%s|%s' \"$HOMEBREW_CACHE\" \"$npm_config_cache\" \"$1\"\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: path)
    }
    let installed = try run(tool, ["mounts","install"] + opt, environment: env)
    try #require(installed.exitCode == 0)
    for name in ["brew","npm","npx"] {
        let result = try run("/usr/bin/env", [name,"arg with spaces"], environment: env)
        #expect(result.stdout == (name == "brew" ? c.root + "/Tools/homebrew|local" : "local|" + c.root + "/Tools/npm") + "|arg with spaces")
    }
    let moved = c.root + "-offline"
    try FileManager.default.moveItem(atPath: c.root, toPath: moved)
    #expect(try run("/usr/bin/env", ["brew","--cache"], environment: env).stdout == "local|local|--cache")
    #expect(try run("/usr/bin/env", ["npx","serve"], environment: env).exitCode == 69)
    #expect(!FileManager.default.fileExists(atPath: c.root))
    try FileManager.default.moveItem(atPath: moved, toPath: c.root)
    #expect(try run(tool, ["mounts","uninstall","--only","npm"] + opt, environment: env).exitCode == 0)
    #expect(try run("/usr/bin/env", ["npm","test"], environment: env).stdout == "local|local|test")
    #expect(try run(tool, ["mounts","uninstall"] + opt, environment: env).exitCode == 0)
    for name in ["brew","npm","npx"] { #expect(!FileManager.default.fileExists(atPath: c.shimDirectory + "/" + name)) }
}

@Test func phaseEightRefusesForeignLauncher() throws {
    let (tool,c) = try selectedTool(["npm"])
    try FileManager.default.createDirectory(atPath: c.shimDirectory, withIntermediateDirectories: true)
    let foreign = c.shimDirectory + "/npx"
    try "owned".write(toFile: foreign, atomically: true, encoding: .utf8)
    let result = try run(tool, ["mounts","install","--scope","user","--root",c.root,"--home",c.home])
    #expect(result.exitCode != 0)
    #expect(try String(contentsOfFile: foreign, encoding: .utf8) == "owned")
    #expect(!FileManager.default.fileExists(atPath: c.shimDirectory + "/npm"))
}

@Test func phaseEightRejectsMissingVMDataAndChecksVMSettings() throws {
    let (tool,c) = try selectedTool(["orbstack","docker"])
    for (id,file,key,image) in [("orbstack","/.orbstack/vmconfig.json","data_dir","data.img.raw"),
                                ("docker","/Library/Group Containers/group.com.docker/settings-store.json","diskImageLocation","Docker.raw")] {
        let path = c.root + "/Tools/" + id
        let args = ["tools","run",id,"--home",c.home,"--root",c.root,"--","/usr/bin/true"]
        #expect(try run(tool, args).exitCode == 78)
        let url = URL(fileURLWithPath: c.home + file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([key:path]).write(to: url)
        #expect(try run(tool, args).exitCode == 78)
        try "fixture".write(toFile: path + "/" + image, atomically: true, encoding: .utf8)
        #expect(try run(tool, args).exitCode == 0)
        try JSONEncoder().encode([key:c.home]).write(to: url)
        #expect(try run(tool, args).exitCode == 78)
    }
}

@Test func phaseEightPNPMAndSwiftPMRespectArguments() throws {
    let (tool,c) = try selectedTool(["pnpm","swiftpm"])
    for (id,exe,arg,flag) in [("pnpm","pnpm","store","--store-dir"),("swiftpm","swift","build","--cache-path")] {
        let bin = c.home + "/" + exe
        try "#!/bin/sh\nprintf '%s\\n' \"$@\"\n".write(toFile: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: bin)
        let args = ["tools","run",id,"--home",c.home,"--root",c.root,"--",bin,arg,"--","tail"]
        let result = try run(tool, args)
        #expect(result.stdout.contains(flag + "\n" + c.root + "/Tools/" + id + "\n"))
        #expect(result.stdout.hasSuffix("--\ntail\n"))
    }
}

@Test func phaseEightExternalVariablesAndCacheSubfoldersAreChecked() throws {
    let mapping = ["bun":"BUN_INSTALL_CACHE_DIR","cargo":"CARGO_HOME","gradle":"GRADLE_USER_HOME",
                   "nvm":"NVM_DIR","playwright":"PLAYWRIGHT_BROWSERS_PATH","ollama":"OLLAMA_MODELS",
                   "colima":"COLIMA_HOME","huggingface":"HF_HUB_CACHE","uv-python":"UV_PYTHON_INSTALL_DIR",
                   "mise":"MISE_DATA_DIR"]
    let ids = mapping.keys.sorted()
    let (tool,c) = try selectedTool(ids + ["go"])
    let opt = ["--root",c.root,"--home",c.home,"--"]
    let env = try run(tool, ["tools","run",ids.joined(separator:",")] + opt + ["/usr/bin/env"])
    for (id,key) in mapping {
        #expect(env.stdout.contains(key + "=" + c.root + "/Tools/" + id))
    }
    try FileManager.default.createSymbolicLink(atPath: c.root + "/Tools/go/build", withDestinationPath: c.home)
    #expect(try run(tool, ["tools","run","go"] + opt + ["/usr/bin/true"]).exitCode == 78)
}

@Test func phaseEightBrewConfigOverridesAreDiagnosed() throws {
    let (tool,c) = try selectedTool(["homebrew"])
    try FileManager.default.createDirectory(atPath: c.home + "/.homebrew", withIntermediateDirectories: true)
    let content = "HOMEBREW_CACHE=/elsewhere\n"
    let file = c.home + "/.homebrew/brew.env"
    try content.write(toFile: file, atomically: true, encoding: .utf8)
    let result = try run(tool, ["tools","run","homebrew","--root",c.root,"--home",c.home,"--","/usr/bin/true"],
                         environment:["XDG_CONFIG_HOME":"","HOMEBREW_XDG_CONFIG_HOME":"","HOME":c.home])
    #expect(result.stderr.contains("brew.env"))
    #expect(try String(contentsOfFile: file, encoding: .utf8) == content)
}

@Test func phaseEightNVMUsesSelectedInstallationWithoutImplicitSwitch() throws {
    let (tool,c) = try selectedTool(["nvm"])
    let opt = ["tools","run","nvm","--root",c.root,"--home",c.home,"--","nvm","exec","arg with spaces"]
    let missing = try run(tool, opt)
    #expect(missing.exitCode == 78)
    let script = """
    [[ "$1" == "--no-use" ]] || exit 29
    nvm() { printf '%s|%s' "$1" "$2"; }
    """
    try script.write(toFile: c.root + "/Tools/nvm/nvm.sh", atomically: true, encoding: .utf8)
    #expect(try run(tool, opt).stdout == "exec|arg with spaces")
}

@Test func phaseNineCompactRejectsUnselectedAndLinkedImages() throws {
    let (tool,c) = try selectedTool(["device-support"])
    let opt = ["mounts","compact","--root",c.root,"--home",c.home,"--dry-run"]
    let mount = try #require(Components.mounts(ids:["device-support"],config:c).first)
    try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true)
    let plan = try run(tool, opt)
    #expect(plan.exitCode == 0 && plan.stdout.contains(mount.imagePath))
    #expect(try run(tool, opt + ["--only","archives"]).exitCode == 64)
    try FileManager.default.moveItem(atPath: mount.imagePath, toPath: mount.imagePath + ".old")
    try FileManager.default.createSymbolicLink(atPath: mount.imagePath, withDestinationPath: c.home)
    #expect(try run(tool,opt).exitCode == 78)
}

@Test func phaseNineComponentsReportTheirPlatformRequirements() throws {
    let (tool,c) = try selectedTool(["go"])
    let result = try run(tool, ["components","--home",c.home,"--json"])
    let records = try #require(JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [[String:Any]])
    #expect(records.count == Components.all.count)
    #expect(records.allSatisfy { $0["minimumMacOS"] as? Int == 13 && $0["supported"] as? Bool == true })
}

@Test func brewKeepsWorkingDuringAnUnfinishedOperationOrWithADamagedConfiguration() throws {
    let (tool,c) = try selectedTool(["homebrew","npm"])
    let bin = c.home + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    for name in ["brew","npm","npx"] {
        try "#!/bin/sh\nprintf '%s' \"$HOMEBREW_CACHE\"\n".write(toFile: bin + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
    }
    let env = ["HOMEBREW_CACHE":"local", "PATH": c.shimDirectory + ":" + bin + ":/usr/bin:/bin"]
    try #require(run(tool, ["mounts","install","--scope","user","--root",c.root,"--home",c.home], environment: env).exitCode == 0)
    func start(_ name: String) throws -> Output { try run("/usr/bin/env", [name], environment: env) }
    #expect(try start("brew").stdout == c.root + "/Tools/homebrew")
    try "{}".write(toFile: MountOperation.path(c), atomically: true, encoding: .utf8)
    let busy = try start("brew")
    #expect(busy.exitCode == 0 && busy.stdout == "local")
    #expect(busy.stderr.contains("using normal cache"))
    #expect(try start("npm").exitCode == 75)
    try FileManager.default.removeItem(atPath: MountOperation.path(c))
    try "broken".write(toFile: c.mountConfigurationPath, atomically: true, encoding: .utf8)
    #expect(try start("brew").stdout == "local")
    #expect(try start("npm").exitCode == 78)
}

// MARK: - launchers for the other default tools

private let launcherNames = ["brew","cargo","uv","uvx","go","pip","pip3","swift","bun","bunx","gradle"]
private let launcherVariables = ["CARGO_HOME","UV_CACHE_DIR","GOCACHE","GOMODCACHE","PIP_CACHE_DIR","BUN_INSTALL_CACHE_DIR","GRADLE_USER_HOME"]

/// Programs that print their settings and arguments, and an install that found them on PATH.
private func launcherLab(programs: [String] = launcherNames) throws -> (tool: String, config: StorageConfig, env: [String: String], install: Output) {
    let (tool, c) = try selectedTool(standardTools)
    let bin = c.home + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let print = launcherVariables.map { "echo \"\($0)=$\($0)\"" }.joined(separator: "\n")
    for name in programs {
        try "#!/bin/sh\n\(print)\necho \"args=$*\"\n".write(toFile: bin + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
    }
    // Only these programs exist, so that the result does not depend on this Mac.
    var env = ["PATH": c.shimDirectory + ":" + bin + ":/bin", "HOME": c.home]
    for name in launcherVariables { env[name] = "" }
    let install = try run(tool, ["mounts","install","--scope","user","--root",c.root,"--home",c.home], environment: env)
    try #require(install.exitCode == 0)
    return (tool, c, env, install)
}

@Test func everyDefaultToolUsesTheDiskUnderItsOwnName() throws {
    let (tool, c, env, install) = try launcherLab()
    #expect(!install.stdout.contains("first on PATH"))
    let store = c.root + "/Tools/"
    for (name, line) in [("cargo","CARGO_HOME=\(store)cargo"), ("uv","UV_CACHE_DIR=\(store)uv"), ("uvx","UV_CACHE_DIR=\(store)uv"),
                         ("go","GOCACHE=\(store)go/build"), ("go","GOMODCACHE=\(store)go/modules"), ("pip","PIP_CACHE_DIR=\(store)pip"),
                         ("pip3","PIP_CACHE_DIR=\(store)pip"), ("bun","BUN_INSTALL_CACHE_DIR=\(store)bun"),
                         ("bunx","BUN_INSTALL_CACHE_DIR=\(store)bun"), ("gradle","GRADLE_USER_HOME=\(store)gradle")] {
        let result = try run("/usr/bin/env", [name, "a b"], environment: env)
        #expect(result.stdout.contains(line + "\n") && result.stdout.contains("args=a b"), "\(name): \(result)")
        #expect(result.stderr.isEmpty)
    }
    #expect(try run("/usr/bin/env", ["swift","build","-v"], environment: env).stdout.contains("args=build --cache-path \(store)swiftpm -v\n"))
    #expect(try run("/usr/bin/env", ["swift","--version"], environment: env).stdout.contains("args=--version\n"))

    // Your own setting wins.
    let own = try run("/usr/bin/env", ["go"], environment: env.merging(["GOCACHE": "/mine"]) { $1 })
    #expect(own.stdout.contains("GOCACHE=/mine\n") && own.stdout.contains("GOMODCACHE=\(store)go/modules\n"))

    // Without the disk everything still runs, also in a shell that has the settings of tools env.
    try FileManager.default.moveItem(atPath: c.root, toPath: c.root + "-offline")
    for name in launcherNames {
        let result = try run("/usr/bin/env", [name, "build"], environment: env.merging(["GOCACHE": store + "go/build"]) { $1 })
        #expect(result.exitCode == 0 && result.stdout.contains("args=build\n"), "\(name): \(result)")
        #expect(!result.stdout.contains(c.root) || name != "go")
        #expect(result.stderr.contains("using normal cache"))
    }
    #expect(try run("/usr/bin/env", ["swift","--version"], environment: env).stderr.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: c.root))
    try FileManager.default.moveItem(atPath: c.root + "-offline", toPath: c.root)

    #expect(try run(tool, ["mounts","uninstall","--scope","user","--root",c.root,"--home",c.home], environment: env).exitCode == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: c.shimDirectory).isEmpty)
}

/// Scripts look for these names to learn whether a program is installed.
@Test func aLauncherIsOnlyMadeForAProgramThatExists() throws {
    let (tool, c, env, install) = try launcherLab(programs: ["go", "uv"])
    let folder = c.shimDirectory
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder).sorted() == ["brew", "go", "uv"])
    #expect(install.stdout.contains("cargo, uvx, pip, pip3, swift, bun, bunx, gradle, not found on PATH"))
    // A uv installed in this very folder stays, even when uv is asked for by name.
    try FileManager.default.removeItem(atPath: folder + "/uv")
    try "mine".write(toFile: folder + "/uv", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder + "/uv")
    let again = try run(tool, ["mounts","install","--only","uv","--scope","user","--root",c.root,"--home",c.home], environment: env)
    #expect(again.exitCode == 0 && again.stdout.contains("tools env"))
    #expect(try String(contentsOfFile: folder + "/uv", encoding: .utf8) == "mine")
}

@Test func shellSettingsReachOtherProgramsAndLeaveWithTheDisk() throws {
    let (tool, c, env, _) = try launcherLab()
    let ask = ["tools","env","--root",c.root,"--home",c.home]
    let shell = env.merging(["PIP_CACHE_DIR": "/mine"]) { $1 }
    let on = try run(tool, ask, environment: shell)
    let after = try run("/bin/sh", ["-c", on.stdout + "echo \"$GRADLE_USER_HOME|$GOCACHE|$PIP_CACHE_DIR|$CARGO_HOME\""], environment: shell)
    #expect(after.stdout == "\(c.root)/Tools/gradle|\(c.root)/Tools/go/build|/mine|\n")
    try FileManager.default.moveItem(atPath: c.root, toPath: c.root + "-offline")
    let off = try run(tool, ask, environment: env.merging(["GRADLE_USER_HOME": c.root + "/Tools/gradle"]) { $1 })
    #expect(off.exitCode == 0 && off.stdout == "unset GRADLE_USER_HOME\n" && off.stderr.contains("normal caches"))
}

@Test func movedCargoAndGradleHomesKeepTheirSettingsOnThisMac() throws {
    let (_, c, env, _) = try launcherLab()
    let files = FileManager.default
    for (path, text) in [("/.cargo/config.toml","[alias]"), ("/.cargo/credentials.toml","secret"), ("/.gradle/gradle.properties","key")] {
        try files.createDirectory(atPath: (c.home + path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: c.home + path, atomically: true, encoding: .utf8)
    }
    func home(_ name: String, _ key: String, in folder: String) throws -> String {
        let result = try run("/bin/sh", ["-c", "cd \"$0\" && exec \(name)", folder], environment: env)
        let line = try #require(result.stdout.split(separator: "\n").first { $0.hasPrefix(key + "=") })
        return String(line.dropFirst(key.count + 1))
    }
    func isLinked(_ path: String, _ target: String) -> Bool { (try? files.destinationOfSymbolicLink(atPath: path)) == target }
    let inside = try home("cargo", "CARGO_HOME", in: c.home)
    let outside = try home("cargo", "CARGO_HOME", in: c.root)
    #expect(inside == c.root + "/Tools/cargo" && outside != inside)
    // Cargo finds the file itself below the home. A second link there would break list aliases.
    #expect(!files.fileExists(atPath: inside + "/config.toml"))
    #expect(isLinked(outside + "/config.toml", c.home + "/.cargo/config.toml"))
    #expect(isLinked(outside + "/registry", "../registry"))
    #expect(isLinked(outside + "/.package-cache", "../.package-cache"))
    for folder in [inside, outside] {
        #expect(isLinked(folder + "/bin", c.home + "/.cargo/bin"))
        #expect(isLinked(folder + "/credentials.toml", c.home + "/.cargo/credentials.toml"))
    }
    #expect(isLinked(try home("gradle", "GRADLE_USER_HOME", in: c.root) + "/gradle.properties", c.home + "/.gradle/gradle.properties"))
}

/// Someone may have moved a cache to the same disk by hand.
@Test func yourOwnSettingWinsAlsoOnTheSameDisk() throws {
    let (tool, c, env, _) = try launcherLab()
    let mine = env.merging(["GOCACHE": c.root + "/mine/go", "CARGO_HOME": c.root + "/mine/cargo", "GRADLE_USER_HOME": c.root + "/mine/gradle"]) { $1 }
    #expect(try run("/usr/bin/env", ["go"], environment: mine).stdout.contains("GOCACHE=\(c.root)/mine/go\n"))
    #expect(try run("/usr/bin/env", ["cargo"], environment: mine).stdout.contains("CARGO_HOME=\(c.root)/mine/cargo\n"))
    let ask = ["tools","env","--root",c.root,"--home",c.home]
    #expect(try !run(tool, ask, environment: mine).stdout.contains("GOCACHE"))
    try FileManager.default.moveItem(atPath: c.root, toPath: c.root + "-offline")
    #expect(try run(tool, ask, environment: mine).stdout.isEmpty)
    #expect(try run("/usr/bin/env", ["go"], environment: mine).stdout.contains("GOCACHE=\(c.root)/mine/go\n"))
}

/// A version manager looks past its own folder for the system program and finds the launcher.
@Test func aLauncherAndAVersionManagerNeverCallEachOtherForever() throws {
    let (_, c, env, _) = try launcherLab()
    let manager = c.home + "/manager", count = c.home + "/count"
    try FileManager.default.createDirectory(atPath: manager, withIntermediateDirectories: true)
    let script = """
    #!/bin/sh
    echo x >> '\(count)'
    [ "$(wc -l < '\(count)')" -lt 20 ] || { echo loop; exit 9; }
    exec '\(c.shimDirectory)/pip3' "$@"

    """
    try script.write(toFile: manager + "/pip3", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: manager + "/pip3")
    let path = c.shimDirectory + ":" + manager + ":" + c.home + "/bin:/usr/bin:/bin"
    let result = try run("/usr/bin/env", ["pip3", "list"], environment: env.merging(["PATH": path]) { $1 })
    #expect(result.exitCode == 0 && result.stdout.contains("args=list\n"), "\(result)")
    #expect(try String(contentsOfFile: count, encoding: .utf8).count < 20)
}

/// `cargo lint` becomes cargo-lint in the same process, which may become cargo again.
@Test func aProgramCanStartItsOwnLauncherAgain() throws {
    let (_, c, env, _) = try launcherLab()
    let first = c.home + "/first"
    try FileManager.default.createDirectory(atPath: first, withIntermediateDirectories: true)
    try "#!/bin/sh\n[ \"$1\" = lint ] && exec cargo real\necho \"first $*\"\n".write(toFile: first + "/cargo", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: first + "/cargo")
    let path = c.shimDirectory + ":" + first + ":" + c.home + "/bin:/bin"
    let result = try run("/usr/bin/env", ["cargo", "lint"], environment: env.merging(["PATH": path]) { $1 })
    #expect(result.exitCode == 0 && result.stdout == "first real\n", "\(result)")

    // Also behind a version manager that never gets further than the launcher.
    let manager = c.home + "/manager"
    try FileManager.default.createDirectory(atPath: manager, withIntermediateDirectories: true)
    try "#!/bin/sh\nexec cargo \"$@\"\n".write(toFile: manager + "/cargo", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: manager + "/cargo")
    let managed = c.shimDirectory + ":" + manager + ":" + first + ":/bin"
    let behind = try run("/usr/bin/env", ["cargo", "lint"], environment: env.merging(["PATH": managed]) { $1 })
    #expect(behind.exitCode == 0 && behind.stdout == "first real\n", "\(behind)")
}

@Test func cargoSettingsWithoutRelativePathsAreRecognized() {
    for text in ["[alias]\nb = [\"build\", \"--release\"]", "[target.x]\nlinker = \"clang\"\nrustflags = [\"-C\", \"link-arg=-fuse-ld=lld\"]",
                 "[build]\ntarget-dir = \"/abs\"\n# include = [\"x\"]", "[registries.a]\nindex = \"sparse+https://a/b/\"", "[net]\ngit-fetch-with-cli = true",
                 "rustflags = [\"-C\", \"link-arg=-fuse-ld=/opt/homebrew/bin/ld64.lld\"]", "[alias]\nx = \"run --manifest-path x/Cargo.toml --\""] {
        #expect(!ToolStorage.hasRelativePath(text), "\(text)")
    }
    for text in ["include = [\n  \"more.toml\",\n]", "paths = [ # mine\n  \"dep\",\n]", "[http]\ncainfo = \"ca.pem\"", "[build]\n\"target-dir\" = \"out\"",
                 "build.target-dir = 'out'", "[[include]]\npath = \"a.toml\"", "[env]\nA = { value = \"x\", relative = true }", "[target.x]\nrunner = [\n\"bin/run\"]",
                 "[install]\nroot = \"tools/rust\"", "[build]\ntarget = \"specs/my.json\"", "[build]\ntarget = \"my.json\"",
                 "[credential-alias]\nmine = \"helpers/cred\"", "[registry]\nglobal-credential-providers = [\"cargo:token\", \"helpers/cred\"]",
                 "[alias]\nb = \"build\"\n[install]\nroot = \"tools/rust\"", "some-later-key = \"a/b\""] {
        #expect(ToolStorage.hasRelativePath(text), "\(text)")
    }
}

@Test func aDamagedConfigurationLeavesNoSettingForAMissingDisk() throws {
    let (tool, c, env, _) = try launcherLab()
    try FileManager.default.moveItem(atPath: c.root, toPath: c.root + "-offline")
    try "broken".write(toFile: c.mountConfigurationPath, atomically: true, encoding: .utf8)
    // A launcher cannot know the root then, only that nobody can make a folder on a missing disk.
    let gone = env.merging(["GOCACHE": "/Volumes/macos-offload-test-gone/Adopted/build"]) { $1 }
    #expect(try run("/usr/bin/env", ["go"], environment: gone).stdout.contains("GOCACHE=\n"))
    let shell = env.merging(["GOCACHE": c.root + "/Adopted/build"]) { $1 }
    #expect(try run(tool, ["tools","env","--root",c.root,"--home",c.home], environment: shell).stdout == "unset GOCACHE\n")
}

@Test func aLauncherKeepsTheEnvironmentAndAcceptsAnyFolder() throws {
    let (_, c, env, _) = try launcherLab()
    let odd = c.home + "/a=b *"
    try FileManager.default.createDirectory(atPath: odd, withIntermediateDirectories: true)
    // Without "#!", a shell or env still runs it.
    try "/usr/bin/env\necho \"args=$*\"\n".write(toFile: odd + "/go", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: odd + "/go")
    let extra = ["PATH": c.shimDirectory + ":" + odd + ":/bin", "dir": "d", "candidate": "c", "path": "p", "status": "5"]
    for command in [["go", "x"], ["MACOS_OFFLOAD_SHIM_BYPASS=1", "go", "x"]] {
        let result = try run("/usr/bin/env", command, environment: env.merging(extra) { $1 })
        #expect(result.exitCode == 0 && result.stdout.contains("args=x\n"), "\(result)")
        for line in ["dir=d", "candidate=c", "path=p", "status=5"] { #expect(result.stdout.contains(line + "\n"), "\(line)") }
    }
}

/// Cargo resolves them from the folder above the one with the file, which a link would change.
@Test(arguments: ["[build]\ntarget-dir = \"out\"\n", "[target.x]\nlinker = \"tools/ld\"\n", "include = [\"more.toml\"]\n"])
func relativePathsInCargoSettingsKeepTheirMeaning(settings: String) throws {
    let (_, c, env, _) = try launcherLab()
    try FileManager.default.createDirectory(atPath: c.home + "/.cargo", withIntermediateDirectories: true)
    try settings.write(toFile: c.home + "/.cargo/config.toml", atomically: true, encoding: .utf8)
    func cargo(in folder: String) throws -> String {
        try run("/bin/sh", ["-c", "cd \"$0\" && exec cargo", folder], environment: env).stdout
    }
    #expect(try cargo(in: c.root).contains("CARGO_HOME=\(c.home)/.cargo\n"))
    #expect(try cargo(in: c.home).contains("CARGO_HOME=\(c.root)/Tools/cargo\n"))
}

/// macOS removes these from every script. Programs that load their own libraries need them.
@Test func aLauncherKeepsDYLDVariables() throws {
    let (tool, c, env, _) = try launcherLab(programs: ["go"])
    let program = c.home + "/bin/go"
    let source = c.home + "/go.c"
    try "#include <stdio.h>\n#include <stdlib.h>\nint main(){printf(\"%s|%s\",getenv(\"DYLD_LIBRARY_PATH\"),getenv(\"GOCACHE\"));}\n"
        .write(toFile: source, atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(atPath: program)
    try #require(run("/usr/bin/cc", ["-o", program, source]).exitCode == 0)
    // env and sh are Apple programs, which lose the variable. Start the launcher itself.
    let result = try run(c.shimDirectory + "/go", [], environment: env.merging(["DYLD_LIBRARY_PATH": "/mine"]) { $1 })
    #expect(result.stdout == "/mine|\(c.root)/Tools/go/build", "\(result)")
    _ = tool
}

/// brew may be what installs this tool again.
@Test func programsStillRunWhenTheToolIsGone() throws {
    let (tool, c, env, _) = try launcherLab()
    let copy = c.home + "/tool/macos-offload"
    try FileManager.default.createDirectory(atPath: c.home + "/tool", withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: tool, toPath: copy)
    try #require(run(copy, ["mounts","repair","--scope","user","--root",c.root,"--home",c.home], environment: env).exitCode == 0)
    #expect(try run("/usr/bin/env", ["brew", "x"], environment: env).stdout.contains("args=x\n"))
    try FileManager.default.removeItem(atPath: copy)
    for shell in ["/bin/sh", "/bin/zsh"] {
        #expect(try run(shell, ["-c", "brew x"], environment: env).stdout.contains("args=x\n"), "\(shell)")
    }
}

// MARK: - review of setup, cleaning and the launchers

private func script(_ text: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}

private func cache(_ folder: String) throws -> String {
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 2_000_000).write(to: URL(fileURLWithPath: folder + "/file"))
    return folder
}

/// Such a wrapper finds the launcher as the next program and starts it as a new process.
@Test func aWrapperThatStartsTheNextProgramAsAChildStillReachesIt() throws {
    let (_, c, env, _) = try launcherLab()
    let count = c.home + "/count"
    for wrapper in ["one", "two"] {
        try script("""
        #!/bin/bash
        echo x >> '\(count)'
        [ "$(wc -l < '\(count)')" -lt 100 ] || { echo loop; exit 9; }
        while IFS= read -r next; do [ "$next" = "$0" ] || break; done < <(type -aP cargo)
        "$next" "$@"
        echo "\(wrapper) $?"

        """, at: c.home + "/\(wrapper)/cargo")
    }
    let path = [c.shimDirectory, c.home + "/one", c.home + "/two", c.home + "/bin", "/usr/bin", "/bin"].joined(separator: ":")
    let result = try run("/usr/bin/env", ["cargo", "x"], environment: env.merging(["PATH": path]) { $1 })
    #expect(result.exitCode == 0 && result.stdout.contains("args=x\n") && !result.stdout.contains("loop"), "\(result)")
}

@Test func aDamagedConfigurationKeepsYourOwnSettingForANewFolder() throws {
    let (_, c, env, _) = try launcherLab()
    try "broken".write(toFile: c.mountConfigurationPath, atomically: true, encoding: .utf8)
    let mine = env.merging(["GRADLE_USER_HOME": c.home + "/new"]) { $1 }
    #expect(try run("/usr/bin/env", ["gradle"], environment: mine).stdout.contains("GRADLE_USER_HOME=\(c.home)/new\n"))
}

@Test func aCacheInUseIsNotDeleted() throws {
    let (tool, c, env, _) = try launcherLab()
    let modules = try cache(c.home + "/go/pkg/mod"), registry = try cache(c.home + "/.cargo/registry")
    let uv = try cache(c.home + "/.cache/uv"), pip = try cache(c.home + "/Library/Caches/pip")
    try "[build]\ntarget-dir = \"out\"\n".write(toFile: c.home + "/.cargo/config.toml", atomically: true, encoding: .utf8)
    let server = Process(), input = Pipe()
    server.executableURL = URL(fileURLWithPath: "/bin/sh")
    server.arguments = ["-c", "read line", uv + "/archive-v0/x/bin/server", "--token=secret"]
    server.standardInput = input
    try server.run()
    defer { server.terminate() }

    let clean = ["tools", "clean", "--home", c.home]
    let settings = env.merging(["GOMODCACHE": modules]) { $1 }
    for arguments in [clean + ["--dry-run"], clean] {
        let result = try run(tool, arguments, environment: settings)
        #expect(result.exitCode == 0 && result.stdout.contains("GOMODCACHE") && result.stdout.contains("PID \(server.processIdentifier)"), "\(result)")
        #expect(result.stdout.contains("relative paths") && !result.stdout.contains("secret"), "\(result)")
        for folder in [modules, registry, uv] { #expect(FileManager.default.fileExists(atPath: folder + "/file"), "\(folder)") }
    }
    #expect(!FileManager.default.fileExists(atPath: pip))

    server.terminate()
    server.waitUntilExit()
    #expect(try run(tool, clean, environment: env).exitCode == 0)
    #expect(!FileManager.default.fileExists(atPath: uv) && !FileManager.default.fileExists(atPath: modules))
    #expect(FileManager.default.fileExists(atPath: registry))
}

/// The conflict was found after the copy, which can take hours, and then undid everything.
@Test func setupWarnsAboutALinkedLauncherFolderAndGoesOn() throws {
    let (tool, c) = try selectedTool(standardTools)
    let dotfiles = c.home + "/dotfiles"
    try FileManager.default.createDirectory(atPath: dotfiles, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: c.home + "/.local", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: c.home + "/.local/bin", withDestinationPath: dotfiles)
    let result = try run(tool, ["setup", "--home", c.home, "--yes", "--no-load"])
    #expect(result.exitCode == 0 && result.stdout.contains("could not set up the xcrun") && result.stdout.contains("Ready."), "\(result)")
    #expect(try FileManager.default.contentsOfDirectory(atPath: dotfiles).isEmpty)
}

@Test func setupWithAnOptionalToolStillOnlyWarnsAboutYourOwnBrew() throws {
    let tool = try #require(builtTool())
    let dir = try reviewTemporaryDirectory()
    try FileManager.default.createDirectory(atPath: dir + "/ssd", withIntermediateDirectories: true)
    try script("#!/bin/sh\n", at: dir + "/home/.local/bin/brew")
    let result = try run(tool, ["setup", "--root", dir + "/ssd", "--home", dir + "/home", "--add", "rustup", "--dry-run"])
    #expect(result.exitCode == 0 && result.stdout.contains("could not set up the brew launcher"), "\(result)")
}

@Test func setupNamesWhatAnOlderInstallDoesNotMove() throws {
    let (tool, c) = try selectedTool(["pip"])
    let result = try run(tool, ["setup", "--home", c.home, "--dry-run"])
    #expect(result.exitCode == 0 && result.stdout.contains("Not on the SSD yet") && result.stdout.contains("device-support"), "\(result)")
    #expect(try run(tool, ["setup", "--home", c.home, "--dry-run", "--add", "gradle"]).stdout.contains("Use gradle storage"))
}

@Test func setupRefusesAnotherDiskAlsoInADryRun() throws {
    let (tool, c) = try selectedTool(["pip"])
    let other = try reviewTemporaryDirectory()
    let result = try run(tool, ["setup", "--root", other, "--home", c.home, "--dry-run"])
    #expect(result.exitCode == 78 && result.stderr.contains(c.root) && result.stderr.contains("mounts restore"), "\(result)")
}

@Test func theShellBlockGoesWhereZshLooks() throws {
    let (tool, c) = try selectedTool(["pip"])
    let folder = c.home + "/.config/zsh"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try "ZDOTDIR=\"$HOME/.config/zsh\"\n".write(toFile: c.home + "/.zshenv", atomically: true, encoding: .utf8)
    let result = try run(tool, ["setup", "--home", c.home, "--yes", "--no-load", "--shell"])
    #expect(result.exitCode == 0 && result.stdout.contains("~/.config/zsh/.zshrc"), "\(result)")
    #expect(try String(contentsOfFile: folder + "/.zshrc", encoding: .utf8).contains("tools env"))
    #expect(!FileManager.default.fileExists(atPath: c.home + "/.zshrc"))
    let removal = try run(tool, ["mounts", "uninstall", "--root", c.root, "--home", c.home])
    #expect(removal.exitCode == 0, "\(removal)")
    #expect(try !String(contentsOfFile: folder + "/.zshrc", encoding: .utf8).contains("macos-offload"))
}

@Test func commandsExplainThemselves() throws {
    let tool = try #require(builtTool())
    let home = try reviewTemporaryDirectory()
    for command in [["setup", "--help"], ["setup", "-h"], ["doctor", "--help", "--home", home], ["tools", "--help"], ["tools", "clean", "--help"]] {
        let result = try run(tool, command)
        #expect(result.exitCode == 0 && result.stdout.contains("--clean-caches"), "\(command)")
    }
}
