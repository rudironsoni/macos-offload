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
    guard case .refuse(let message, let exitCode) = WrapperRunner(runner: runner).plan(.xcodebuild, arguments: ["-scheme", "App"], config: gone, dryRun: true) else {
        Issue.record("expected refuse")
        return
    }
    #expect(exitCode == 69)
    #expect(message.contains("configured external root is not available"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: home).isEmpty)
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
    let dryRun = try run(
        tool,
        ["wrap-xcodebuild", "--root", "\(base)/no-disk", "--home", untouchedHome, "-scheme", "App"],
        environment: ["XCODE_SHIM_DRY_RUN": "1"]
    )
    #expect(dryRun.exitCode == 69)
    #expect(dryRun.stderr.contains("xcodebuild was not started"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: untouchedHome).isEmpty, "a dry run writes nothing")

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
    let path = "\(NSTemporaryDirectory())macos-offload-review-\(UUID().uuidString)"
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
    let preview = try run(tool, ["xcodes","runtime-download","iOS 27"] + paths)
    #expect(preview.exitCode == (enoughSpace ? 0 : 73))
    if !enoughSpace { #expect(preview.stderr.contains("insufficient free space")) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
}
