import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }

private func write(_ text: String, to path: String, mode: Int = 0o644) throws {
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

private func yolo(_ ids: String...) -> ComponentRequest { ComponentRequest(profile: .yolo, only: ids) }

/// The checks of this home, with the settings of its user.
private func checks(_ world: ComponentWorld, _ settings: [String: String] = [:], home: String? = nil) -> [DoctorCheck] {
    var actions = world.actions
    actions.environment = settings.merging(["HOME": home ?? world.config.home]) { $1 }
    return actions.localChecks(config: world.config)
}

// MARK: - where Docker and OrbStack keep their data

private let dockerSettings = "/Library/Group Containers/group.com.docker/settings-store.json"

@Test(arguments: ["DataFolder", "dataFolder", "diskImageLocation"])
func everyNameOfTheDockerFolderIsAccepted(key: String) throws {
    let world = try ComponentWorld()
    let place = world.config.root + "/Docker"
    _ = try world.install(yolo("docker"))
    try write("data", to: place + "/Docker.raw")
    try write(#"{"\#(key)":"\#(place)"}"#, to: world.config.home + dockerSettings)
    _ = try world.actions.transferTool("docker", action: "adopt", path: place, config: world.config, dryRun: false)
    #expect(world.actions.toolChecks(world.config).first?.status == .pass)
}

@Test(arguments: [#"{"other":"x"}"#, #"{"DataFolder":"/elsewhere"}"#, #"{"DataFolder":"Docker"}"#, "broken"])
func aMissingOrWrongDockerFolderIsRefused(settings: String) throws {
    let world = try ComponentWorld()
    let place = world.config.root + "/Docker"
    _ = try world.install(yolo("docker"))
    try write("data", to: place + "/Docker.raw")
    try write(settings, to: world.config.home + dockerSettings)
    let error = #expect(throws: CommandError.self) {
        try world.actions.transferTool("docker", action: "adopt", path: place, config: world.config, dryRun: false)
    }
    #expect(error?.exitCode == 78 && error?.message.contains("Docker.raw") == true)
    #expect(world.actions.toolChecks(world.config).first?.status == .warn)
}

// MARK: - old versions of OrbStack

/// An install whose OrbStack has this version and keeps its data on the disk.
private func orbStackWorld(_ info: String?) throws -> (world: ComponentWorld, place: String) {
    let world = try ComponentWorld()
    let place = world.config.root + "/OrbStack"
    _ = try world.install(yolo("orbstack"))
    try write("data", to: place + "/data.img.raw")
    try write(#"{"data_dir":"\#(place)"}"#, to: world.config.home + "/.orbstack/vmconfig.json")
    let app = world.config.home + "/Applications/OrbStack.app/Contents"
    try fm.createDirectory(atPath: app, withIntermediateDirectories: true)
    if let info { try write(info, to: app + "/Info.plist") }
    return (world, place)
}

private func plist(_ version: String) -> String {
    "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>"
}

@Test(arguments: [("2.2.3", true), ("2.2", true), ("1.11.3", true), ("2.2.4", false), ("2.2.10", false), ("2.3", false), ("3.0.0", false)])
func anOldOrbStackIsNamedBeforeItsDataGoesToTheDisk(version: String, isOld: Bool) throws {
    let (world, place) = try orbStackWorld(plist(version))
    let found = checks(world).filter { $0.label.contains("OrbStack") }
    #expect(found.map(\.status) == (isOld ? [.warn] : []), "\(found)")
    let plan = try world.actions.transferTool("orbstack", action: "adopt", path: place, config: world.config, dryRun: true)
    for text in isOld ? [plan, found.first?.detail ?? ""] : [] {
        #expect(text.contains("OrbStack \(version)") && text.contains("empty disk") && text.contains("Update it to 2.2.4 or later"), "\(text)")
    }
    #expect(plan.contains("Warning: ") == isOld, "\(plan)")
}

@Test(arguments: [nil, "broken", plist(""), plist("next")])
func anOrbStackWithoutAReadableVersionIsNamed(info: String?) throws {
    let (world, place) = try orbStackWorld(info)
    let found = checks(world).filter { $0.label.contains("OrbStack") }
    #expect(found.count == 1 && found.first?.status == .warn && found.first?.detail?.contains("2.2.4 or later") == true, "\(found)")
    #expect(try world.actions.transferTool("orbstack", action: "adopt", path: place, config: world.config, dryRun: true).contains("Warning: "))
}

/// Also when only OrbStack itself was told to use the disk, and while the disk is away.
@Test func anOldOrbStackIsNamedWhereverItsDataIsOnTheDisk() throws {
    let (world, _) = try orbStackWorld(plist("2.2.3"))
    _ = try world.install(ComponentRequest(only: ["pip"]))
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["orbstack"]), config: world.config, dryRun: false)
    #expect(world.saved()?.components == ["pip"])
    #expect(checks(world).contains { $0.label.contains("OrbStack") })
    _ = try world.install(yolo("orbstack"))
    try fm.removeItem(atPath: world.config.home + "/.orbstack")
    #expect(checks(world).contains { $0.label.contains("OrbStack") }, "selected, and not moved yet")
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["orbstack"]), config: world.config, dryRun: false)
    // Its data is on this Mac, and the component is off.
    try write(#"{"data_dir":"/elsewhere"}"#, to: world.config.home + "/.orbstack/vmconfig.json")
    #expect(!checks(world).contains { $0.label.contains("OrbStack") })
}

/// The same words as in doctor, before the data goes to the disk.
@Test func installAndSetupNameAnOldOrbStack() throws {
    for (version, isOld) in [("2.2.3", true), ("2.2.4", false)] {
        let (world, place) = try orbStackWorld(plist(version))
        let text = checks(world).first { $0.label.contains("OrbStack") }?.detail
        #expect((text != nil) == isOld)
        func setup() throws -> [String] {
            let said = LockedBox([String]())
            var setup = Setup(runner: world.runner, ask: { _ in nil }, say: { line in said.update { $0.append(line) } })
            setup.actions = world.actions
            setup.applications = try engineTemporaryDirectory()
            var options = Setup.Options(toolPath: "/tmp/macos-offload")
            (options.load, options.shell, options.yes, options.dryRun) = (false, false, true, true)
            try setup.run(config: world.config, options: options)
            return said.value
        }
        func check(_ lines: [String], _ place: String) {
            let found = lines.filter { $0.contains("replace a disconnected data drive") }
            #expect(found == (text.map { ["Warning: " + $0] } ?? []), "\(place) \(version): \(lines)")
        }
        check(try setup(), "setup, with the data on the disk")
        check(world.actions.installPlan(config: world.config, request: .none, policy: .requireChoice).lines, "repair")
        // Setup also names it with the steps that move the data from this Mac.
        let local = world.config.home + "/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img.raw"
        try write("", to: local)
        try Data(repeating: 7, count: 101_000_000).write(to: URL(fileURLWithPath: local))
        check(try setup(), "setup, with data on both")
        _ = try world.install(ComponentRequest(only: ["pip"]))
        _ = try world.actions.uninstall(components: ComponentRequest(only: ["orbstack"]), config: world.config, dryRun: false)
        try fm.removeItem(atPath: world.config.home + "/.orbstack")
        try fm.removeItem(atPath: place)
        check(try setup(), "setup, with the data on this Mac")
        check(world.actions.installPlan(config: world.config, request: yolo("orbstack"), policy: .requireChoice).lines, "install")
        #expect(!world.actions.installPlan(config: world.config, request: .none, policy: .requireChoice).lines.contains { $0.contains("OrbStack") })
    }
}

@Test func toolsRunNamesAnOldOrbStack() throws {
    let tool = try #require(builtTool())
    for (version, isOld) in [("2.2.3", true), ("2.2.4", false)] {
        let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        try fm.createDirectory(atPath: config.xcodeRoot, withIntermediateDirectories: true)
        // Without this file an install allocates 2 GiB.
        try Data([0]).write(to: URL(fileURLWithPath: config.spaceReservePath))
        let place = ["--root", config.root, "--home", config.home]
        func run(_ words: [String]) throws -> ProcessResult {
            try SystemCommandRunner().run(tool, arguments: words, environment: ["HOME": config.home], timeoutSeconds: 60)
        }
        let install = try run(["mounts", "install", "--profile", "yolo", "--only", "orbstack", "--scope", "user"] + place)
        try #require(install.exitCode == 0, "\(install)")
        try write(plist(version), to: config.home + "/Applications/OrbStack.app/Contents/Info.plist")
        try write("data", to: config.root + "/Tools/orbstack/data.img.raw")
        try write(#"{"data_dir":"\#(config.root)/Tools/orbstack"}"#, to: config.home + "/.orbstack/vmconfig.json")
        let result = try run(["tools", "run", "orbstack"] + place + ["--", "/bin/echo", "started"])
        #expect(result.exitCode == 0 && result.stdout == "started\n", "\(result)")
        let text = VMData.orbStackProblem(home: config.home).map { "macos-offload: warning: \($0.detail)\n" }
        #expect(result.stderr == (text ?? "") && (text != nil) == isOld, "\(result)")
    }
}

/// A failed mount explains itself in one line. What is wrong with this Mac still needs its own.
@Test func plainStatusShowsProblemsOfThisMacWhileAMountHasFailed() throws {
    let (world, _) = try orbStackWorld(plist("2.2.3"))
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", "ollama"]))
    world.state.detach(try #require(Components.mounts(ids: ["archives"], config: world.config).first))
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: world.config.mountArchivesMount)
    try write("x", to: world.config.mountArchivesMount + "/New.xcarchive")
    var actions = world.actions
    actions.environment = ["HOME": world.config.home, "OLLAMA_MODELS": "/elsewhere"]
    let report = actions.status(config: world.config, scope: .user)
    #expect(report.lifecycle?.state == .failed && !report.isOffline)
    let lines = MountStatusFormatter.messages(for: report)
    #expect(lines.first?.hasPrefix("FAIL mount lifecycle failed") == true, "\(lines)")
    for text in ["OrbStack 2.2.3", "OLLAMA_MODELS is set to /elsewhere", "WARN Local files in archives", "WARN Mount agent is running"] {
        #expect(lines.contains { $0.contains(text) }, "\(text): \(lines)")
    }
    // The line about the mount says it already.
    #expect(!lines.contains { $0.contains("Mount archives is mounted at") }, "\(lines)")
}

// MARK: - Ollama with another folder

@Test func anOllamaThatReadsAnotherFolderIsNamed() throws {
    let world = try ComponentWorld()
    let usual = world.config.home + "/.ollama/models"
    _ = try world.install(yolo("ollama"))
    func named(_ value: String, home: String? = nil) -> [DoctorCheck] {
        checks(world, ["OLLAMA_MODELS": value], home: home).filter { $0.label.contains("Ollama") }
    }
    let found = named("/elsewhere")
    #expect(found.count == 1 && found.first?.status == .warn, "\(found)")
    #expect(found.first?.detail?.contains("OLLAMA_MODELS is set to /elsewhere") == true && found.first?.detail?.contains(usual) == true)
    #expect(named("").isEmpty && named(usual).isEmpty && named(usual + "/").isEmpty)
    #expect(named("/elsewhere", home: "/Users/other").isEmpty)
    // Without the component the folder is the user's own business.
    let other = try ComponentWorld()
    _ = try other.install(ComponentRequest(only: ["pip"]))
    #expect(!checks(other, ["OLLAMA_MODELS": "/elsewhere"]).contains { $0.label.contains("Ollama") })
}

/// The app keeps its settings in a database that it can have open.
@Test func theFolderInTheSettingsOfTheOllamaAppIsNamed() throws {
    let world = try ComponentWorld()
    let folder = world.config.home + "/Library/Application Support/Ollama", file = folder + "/db.sqlite"
    _ = try world.install(yolo("ollama"))
    try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
    func sql(_ text: String) throws { try #require(SystemCommandRunner().run("/usr/bin/sqlite3", arguments: [file, text], environment: [:]).succeeded) }
    func found() throws -> [DoctorCheck] {
        let before = try fm.contentsOfDirectory(atPath: folder).sorted()
        defer { #expect((try? fm.contentsOfDirectory(atPath: folder).sorted()) == before, "reading must leave no file") }
        return checks(world).filter { $0.label.contains("Ollama") }
    }
    #expect(try found().isEmpty)
    try sql("PRAGMA journal_mode=WAL; CREATE TABLE settings (id INTEGER, models TEXT NOT NULL DEFAULT ''); INSERT INTO settings (id) VALUES (1);")
    #expect(try found().isEmpty)
    try sql("UPDATE settings SET models = '\(world.config.home)/.ollama/models'")
    #expect(try found().isEmpty)
    // The app ignores a folder that is not there, and Ollama uses the usual one.
    try sql("UPDATE settings SET models = '/no/such/folder'")
    #expect(try found().isEmpty)
    let elsewhere = try engineTemporaryDirectory(), new = try engineTemporaryDirectory()
    try sql("UPDATE settings SET models = '\(elsewhere)'")
    let named = try found()
    #expect(named.count == 1 && named.first?.status == .warn && named.first?.detail?.contains(elsewhere) == true, "\(named)")
    #expect(named.first?.detail?.contains(world.config.home + "/.ollama/models") == true)

    // The app is open, and its last change is only in the log of the database.
    let app = Process(), input = Pipe(), output = Pipe()
    app.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    app.arguments = [file]
    (app.standardInput, app.standardOutput) = (input, output)
    try app.run()
    try input.fileHandleForWriting.write(contentsOf: Data("UPDATE settings SET models = '\(new)'; SELECT 'done';\n".utf8))
    _ = output.fileHandleForReading.availableData
    #expect(try found().first?.detail?.contains(new) == true)
    // It crashed, and its log stays.
    kill(app.processIdentifier, SIGKILL)
    app.waitUntilExit()
    #expect(try found().first?.detail?.contains(new) == true)
}

@Test func aBrokenDatabaseOfTheOllamaAppIsNoAnswer() throws {
    let world = try ComponentWorld()
    _ = try world.install(yolo("ollama"))
    try write("no database", to: world.config.home + "/Library/Application Support/Ollama/db.sqlite")
    #expect(!checks(world).contains { $0.label.contains("Ollama") })
}

// MARK: - CocoaPods

/// An install with this component, a pod that prints its settings, and the launcher.
private struct PodLab {
    let config: StorageConfig
    let tool: String
    let store: String
    var env: [String: String]

    init() throws {
        tool = try #require(builtTool())
        config = StorageConfig(root: try engineTemporaryDirectory() + "/disk", home: try engineTemporaryDirectory())
        store = config.root + "/Tools/cocoapods.noindex"
        try fm.createDirectory(atPath: config.xcodeRoot, withIntermediateDirectories: true)
        // Without this file an install allocates 2 GiB.
        try Data([0]).write(to: URL(fileURLWithPath: config.spaceReservePath))
        try write("#!/bin/sh\necho \"$CP_CACHE_DIR|$CP_HOME_DIR|$*\"\n", to: config.home + "/bin/pod", mode: 0o755)
        env = ["PATH": config.shimDirectory + ":" + config.home + "/bin:/usr/bin:/bin", "HOME": config.home, "CP_CACHE_DIR": "", "CP_HOME_DIR": ""]
        let result = try run([tool, "mounts", "install", "--only", "cocoapods", "--scope", "user", "--root", config.root, "--home", config.home])
        try #require(result.exitCode == 0, "\(result)")
    }

    func run(_ words: [String], _ more: [String: String] = [:]) throws -> ProcessResult {
        try SystemCommandRunner().run("/usr/bin/env", arguments: words, environment: env.merging(more) { $1 }, timeoutSeconds: 60)
    }
    func pod(_ more: [String: String] = [:]) throws -> ProcessResult { try run(["pod", "install"], more) }
    func shell(_ more: [String: String] = [:]) throws -> String {
        try run([tool, "tools", "env", "--root", config.root, "--home", config.home], more).stdout
    }
}

@Test func podUsesTheDiskAndItsUsualCacheWithoutIt() throws {
    let lab = try PodLab()
    #expect(try lab.pod().stdout == "\(lab.store)||install\n")
    #expect(try lab.shell() == "export CP_CACHE_DIR=\(lab.store.shellQuoted)\n")
    try fm.moveItem(atPath: lab.config.root, toPath: lab.config.root + "-away")
    // Also in a shell that still has the setting of tools env.
    let away = try lab.pod(["CP_CACHE_DIR": lab.store])
    #expect(away.exitCode == 0 && away.stdout == "||install\n" && away.stderr.contains("cocoapods is using normal cache"), "\(away)")
    #expect(try lab.shell(["CP_CACHE_DIR": lab.store]) == "unset CP_CACHE_DIR\n")
    #expect(!fm.fileExists(atPath: lab.config.root))
}

@Test func yourOwnFolderOfCocoaPodsWins() throws {
    let lab = try PodLab()
    #expect(try lab.pod(["CP_CACHE_DIR": "/mine"]).stdout == "/mine||install\n")
    #expect(try lab.pod(["CP_HOME_DIR": "/mine"]).stdout == "|/mine|install\n")
    #expect(try lab.shell(["CP_CACHE_DIR": "/mine"]).isEmpty && lab.shell(["CP_HOME_DIR": "/mine"]).isEmpty)
    // CP_HOME_DIR came after tools env had set the other one.
    #expect(try lab.pod(["CP_HOME_DIR": "/mine", "CP_CACHE_DIR": lab.store]).stdout == "|/mine|install\n")
    #expect(try lab.shell(["CP_HOME_DIR": "/mine", "CP_CACHE_DIR": lab.store]) == "unset CP_CACHE_DIR\n")
    // CP_CACHE_DIR would also win over the settings file.
    for line in ["cache_root: /mine", ":cache_root: /mine"] {
        try write("---\nverbose: true\n\(line)\n", to: lab.config.home + "/.cocoapods/config.yaml")
        #expect(try lab.pod().stdout == "||install\n" && lab.shell().isEmpty, "\(line)")
    }
    try write("---\n# cache_root: /mine\nverbose: true\n", to: lab.config.home + "/.cocoapods/config.yaml")
    #expect(try lab.pod().stdout == "\(lab.store)||install\n")
}

@Test func anInstallThatIsThereGainsCocoaPodsOnlyWhenAsked() throws {
    #expect(try Components.select(.none).contains("cocoapods"))
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["pip"]))
    _ = try world.install()
    #expect(world.saved()?.components == ["pip"] && world.saved()?.toolDirectories?["cocoapods"] == nil)
    _ = try world.install(ComponentRequest(only: ["cocoapods"]))
    #expect(world.saved()?.components == ["pip", "cocoapods"])
}
