import Foundation
import Testing
@testable import MacOSOffloadCore

private let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/someone")
private let away = CommandError("\(MountActions.rootUnavailable): /Volumes/ExternalXcode", exitCode: 69)

private func planAway(_ arguments: [String], ids: [String] = ["devices", "derived-data", "archives"], custom: String? = nil) -> WrapperPlan {
    WrapperRunner.plan(.xcodebuild, arguments: arguments, config: config, environment: [:], mounts: Components.mounts(ids: ids, config: config),
                       customDerivedData: { custom }, applications: "/nowhere") { throw away }
}

private func warning(_ plan: WrapperPlan) -> String? {
    guard case .exec(_, _, _, let warning) = plan else { Issue.record("expected exec, got \(plan)"); return nil }
    return warning
}

private func refusal(_ plan: WrapperPlan) -> String {
    guard case .refuse(let message, 69) = plan else { Issue.record("expected refuse, got \(plan)"); return "" }
    return message
}

// MARK: - what a command needs

@Test func aDestinationWithoutAPlatformMentionsTheSimulators() throws {
    for destination in ["id=0A1B", "name=iPhone 17,OS=latest", "arch=arm64,id=0A1B"] {
        let elsewhere = try #require(warning(planAway(["-scheme", "A", "-derivedDataPath", "/tmp/dd", "-destination", destination, "test"])))
        #expect(elsewhere.contains("simulator") && !elsewhere.contains("\n"), "\(destination)")
        #expect(refusal(planAway(["-scheme", "A", "-destination", destination])).contains("If the destination is a simulator"))
    }
    for destination in ["platform=macOS", "platform=iOS,id=0A1B", "generic/platform=iOS"] {
        let line = try #require(warning(planAway(["-scheme", "A", "-derivedDataPath", "/tmp/dd", "-destination", destination])))
        #expect(!line.contains("simulator"), "\(destination)")
    }
    // The simulators are on the Mac in this install.
    let noDevices = warning(planAway(["-scheme", "A", "-derivedDataPath", "/tmp/dd", "-destination", "id=0A1B"], ids: ["archives"]))
    #expect(noDevices?.contains("simulator") == false)
}

@Test func theListOfDestinationsSaysThatSimulatorsAreMissing() throws {
    let line = try #require(warning(planAway(["-showdestinations", "-scheme", "A"])))
    #expect(line.contains("simulators on the external disk are not listed") && !line.contains("\n"))
    #expect(warning(planAway(["-list"]))?.contains("simulators") == false)
}

@Test func aBuildFollowsTheDerivedDataFolderSetInXcode() {
    let build = ["-scheme", "A", "build"]
    #expect(warning(planAway(build, custom: "/Users/someone/Builds"))?.contains("running xcodebuild without it") == true)
    #expect(refusal(planAway(build, custom: config.root + "/Builds")).contains("DerivedData"))
    #expect(refusal(planAway(build)).contains("DerivedData"))
    // Also when this install does not manage DerivedData.
    #expect(refusal(planAway(build, ids: ["devices"], custom: config.root + "/Builds")).contains("DerivedData"))
    // The user's option wins, and an archive and a selected Xcode still need their place.
    #expect(warning(planAway(build + ["-derivedDataPath", "/tmp/dd"], custom: config.root + "/Builds")) != nil)
    #expect(refusal(planAway(["-scheme", "A", "archive"], custom: "/Users/someone/Builds")).contains("-archivePath"))
    _ = refusal(planAway(build, ids: ["xcode-apps"], custom: "/Users/someone/Builds"))
}

@Test func theDerivedDataSettingIsReadFromXcode() {
    let home = StorageConfig(root: "/x", home: NSHomeDirectory())
    let folder = FileManager.default.currentDirectoryPath
    func read(_ value: String?, _ arguments: [String] = []) -> (String?, [String]) {
        let runner = EngineRunner { _, _ in ProcessResult(exitCode: value == nil ? 1 : 0, stdout: (value ?? "") + "\n", stderr: "") }
        return (WrapperRunner(runner: runner).customDerivedData(arguments, config: home), runner.commands)
    }
    #expect(read(nil).0 == nil)
    #expect(read("/Users/x/DD").0 == "/Users/x/DD")
    #expect(read("/Users/x/DD").1 == ["/usr/bin/defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation"])
    // A relative folder starts beside the project.
    #expect(read("Build", ["-project", "/src/App/A.xcodeproj"]).0 == "/src/App/Build")
    #expect(read("Build", ["-workspace", "App/A.xcworkspace"]).0 == folder + "/App/Build")
    #expect(read("Build").0 == folder + "/Build")
    // The settings of this account say nothing about another home.
    let other = EngineRunner()
    #expect(WrapperRunner(runner: other).customDerivedData([], config: config) == nil)
    #expect(other.commands.isEmpty)
}

@Test func theUsersOwnTemporaryFolderIsKept() {
    func temporary(_ value: String?) -> String? {
        let environment = value.map { ["TMPDIR": $0] } ?? [:]
        let plan = WrapperRunner.plan(.simctl, arguments: ["boot", "A"], config: config, environment: environment) { config.replacingRoot("/Volumes/ExternalXcode 1") }
        guard case .exec(_, _, let added, _) = plan else { return nil }
        return added["TMPDIR"]
    }
    let disk = "/Volumes/ExternalXcode 1/Xcode/tmp/"
    for value in [nil, "", "/var/folders/7k/abc_0/T/", "/private/var/folders/7k/abc_0/T", config.tmp, config.tmp + "/"] {
        #expect(temporary(value) == disk, "\(value ?? "unset")")
    }
    for value in ["/tmp/mine", "/Volumes/Scratch/", "/var/folders/7k/abc_0/T/job-1"] {
        #expect(temporary(value) == nil, "\(value)")
    }
}

// MARK: - an Xcode that is away

@Test func aCommandThatPassesThroughNamesTheMissingXcode() throws {
    let line = "macos-offload: Xcode is away"
    func plan(_ kind: WrapperKind, _ arguments: [String], ids: [String], environment: [String: String] = [:]) -> String? {
        warning(WrapperRunner.plan(kind, arguments: arguments, config: config, environment: environment, mounts: Components.mounts(ids: ids, config: config),
                                   missingXcode: { line }) { Issue.record("disk used"); return config })
    }
    #expect(plan(.xcrun, ["git", "status"], ids: ["xcode-apps"]) == line)
    #expect(plan(.xcodebuild, ["-version"], ids: ["xcode-apps"]) == line)
    #expect(plan(.xcrun, ["git", "status"], ids: ["devices"]) == nil)
    #expect(plan(.xcrun, ["git"], ids: ["xcode-apps"], environment: [WrapperRunner.bypassVariable: "1"]) == nil)
}

/// Only the Xcode that is selected decides, not the one that is on the disk as well.
@Test func aRefusalForTheXcodeOnTheDiskNamesTheWayOutThatWorks() throws {
    let mac = try engineTemporaryDirectory() + "/Xcode.app/Contents/Developer"
    try FileManager.default.createDirectory(atPath: mac, withIntermediateDirectories: true)
    let none = try engineTemporaryDirectory()
    func plan(_ arguments: [String], selected: String?, ids: [String] = ["xcode-apps", "derived-data"], environment: [String: String] = [:],
              kind: WrapperKind = .xcodebuild) -> WrapperPlan {
        WrapperRunner.plan(kind, arguments: arguments, config: config, environment: environment, mounts: Components.mounts(ids: ids, config: config),
                           selectedXcode: { selected }, applications: none) { throw away }
    }
    let onDisk = config.appMount + "/Xcode.app/Contents/Developer"
    let elsewhere = ["-scheme", "App", "-derivedDataPath", "/tmp/dd", "build"]
    for selected in [onDisk, config.root + "/Xcode.app/Contents/Developer", "/Applications/Gone.app/Contents/Developer", nil] {
        for (kind, arguments) in [(WrapperKind.xcodebuild, elsewhere), (.xcodebuild, ["-list"]), (.xcrun, ["xcodebuild", "-list"])] {
            let text = refusal(plan(arguments, selected: selected, kind: kind))
            #expect(text.contains("Xcode") && text.contains("external disk") && text.contains(XcodesCompatibilityActions.recovery), "\(text)")
            #expect(!text.contains("derivedDataPath") && !text.contains("DerivedData") && !text.contains(WrapperRunner.bypassVariable), "\(text)")
            if let selected { #expect(text.contains(selected)) }
        }
    }
    let variable = refusal(plan(["-list"], selected: onDisk, environment: ["DEVELOPER_DIR": onDisk]))
    #expect(variable.contains("unset DEVELOPER_DIR"))

    // After the user selected one on this Mac, the command needs only what it needs anyway.
    #expect(warning(plan(elsewhere, selected: mac))?.contains("running xcodebuild without it") == true)
    #expect(warning(plan(["-list"], selected: mac)) != nil)
    #expect(refusal(plan(["-scheme", "App", "build"], selected: mac)).contains("DerivedData"))
}

@Test func theMissingXcodeIsFoundWithoutStartingAnything() throws {
    let work = try engineTemporaryDirectory()
    let link = work + "/link"
    func line(_ environment: [String: String] = [:]) -> String? { WrapperRunner.missingXcode(environment: environment, links: [link]) }
    #expect(line() == nil)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: work + "/Xcode.app/Contents/Developer")
    let selected = try #require(line())
    #expect(selected.contains(XcodesCompatibilityActions.recovery) && selected.contains(work + "/Xcode.app") && !selected.contains("\n"))
    // DEVELOPER_DIR wins over the selected folder.
    #expect(line(["DEVELOPER_DIR": work]) == nil)
    let variable = try #require(line(["DEVELOPER_DIR": work + "/gone"]))
    #expect(variable.contains("unset DEVELOPER_DIR") && !variable.contains("xcode-select"))
    try FileManager.default.createDirectory(atPath: work + "/Xcode.app/Contents/Developer", withIntermediateDirectories: true)
    #expect(line() == nil)
}

@Test func aSelectedXcodeThatIsGoneFailsWhereverItWas() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ["npm"]),
                                  config: c, fileManager: .default)
    for selected in ["/Volumes/Other SSD/Xcode.app/Contents/Developer", "/Applications/Gone.app/Contents/Developer", c.xcodeRoot + "/Xcode.app/Contents/Developer"] {
        let runner = EngineRunner { exe, _ in exe == "/usr/bin/xcode-select" ? ProcessResult(exitCode: 0, stdout: selected + "\n", stderr: "") : nil }
        let warning = try #require(XcodesCompatibilityActions(runner: runner, environment: [:]).selectionWarning(c))
        #expect(warning.status == .fail && warning.humanLine.contains(XcodesCompatibilityActions.recovery) && warning.humanLine.contains(selected))
        // An install with only tools reports it too.
        let doctor = Doctor(runner: runner).run(config: c, requireShims: false, validateSimctl: false)
        #expect(doctor.checks.contains { $0.humanLine == warning.humanLine })
    }
}

@Test func aDeadDeveloperDirIsReported() throws {
    let runner = EngineRunner { exe, _ in
        exe == "/usr/bin/xcode-select" ? ProcessResult(exitCode: 0, stdout: "/Library/Developer/CommandLineTools\n", stderr: "") : nil
    }
    func warning(_ environment: [String: String]) -> DoctorCheck? {
        XcodesCompatibilityActions(runner: runner, environment: environment).selectionWarning(config)
    }
    #expect(warning([:]) == nil && warning(["DEVELOPER_DIR": ""]) == nil && warning(["DEVELOPER_DIR": "/Library"]) == nil)
    let dead = try #require(warning(["DEVELOPER_DIR": "/Volumes/gone/Xcode.app"]))
    #expect(dead.status == .fail && dead.humanLine.contains("/Volumes/gone/Xcode.app") && dead.humanLine.contains("unset DEVELOPER_DIR"))
    let report = XcodesCompatibilityActions(runner: runner, environment: ["DEVELOPER_DIR": "/Volumes/gone/Xcode.app"]).doctor(config: config, requireXcodes: false, strict: false)
    #expect(report.checks.contains { $0.humanLine == dead.humanLine })
}

// MARK: - sim

@Test func simCommandsExplainAMissingDiskAndNeverShowAnEmptyList() throws {
    let home = try engineTemporaryDirectory()
    func save(_ ids: [String]) throws {
        let c = StorageConfig(root: home + "/no-disk", home: home)
        try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "local:gone", components: ids), config: c, fileManager: .default)
    }
    let runner = EngineRunner { exe, _ in exe == "/usr/bin/xcrun" ? ProcessResult(exitCode: 0, stdout: "== Devices ==\n", stderr: "") : nil }
    let places = try placesWithAnXcode()
    func sim() throws -> SimulatorActions { try SimulatorActions.installed(home: home, runner: runner, environment: [:], places: places) }
    let id = UUID().uuidString
    let calls: [(SimulatorActions) throws -> Void] = [
        { _ = try $0.listDevices(availableOnly: true) },
        { _ = try $0.recreate(name: "A", deviceType: "B", runtime: "C", boot: false, bootTimeoutSeconds: 1) },
        { _ = try $0.reset(name: "A", deviceType: "B", runtime: "C", boot: false, verify: false, bootTimeoutSeconds: 1, screenshotPath: nil) },
        { _ = try $0.verify(name: "A", udid: nil, bootTimeoutSeconds: 1, screenshotPath: nil) },
        { _ = try $0.open(name: nil, udid: id, bootTimeoutSeconds: 1) }
    ]
    try save(["devices"])
    for call in calls {
        let error = #expect(throws: CommandError.self) { try call(try sim()) }
        #expect(error?.exitCode == 69 && error?.message.contains("simulators are stored on the external disk") == true)
        #expect(error?.message.contains("Connect the disk") == true)
    }
    #expect(!runner.commands.contains { $0.contains("simctl") })
    // Runtimes are not in the device folder.
    #expect(try sim().listRuntimes() == "== Devices ==\n")
    // Simulators that stay on the Mac need no disk.
    try save(["archives"])
    #expect(try sim().listDevices(availableOnly: true) == "== Devices ==\n")
}
