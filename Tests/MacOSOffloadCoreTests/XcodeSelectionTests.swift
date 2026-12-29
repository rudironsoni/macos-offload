import Foundation
import Testing
@testable import MacOSOffloadCore

private let tools = "/Library/Developer/CommandLineTools"

/// With a simctl, so that it counts as an Xcode for the commands of this tool.
private func xcode(_ path: String, version: String = "27") throws {
    let bin = path + "/Contents/Developer/usr/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try "#!/bin/sh\n".write(toFile: bin + "/simctl", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/simctl")
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": version, "CFBundleVersion": "27000"]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
}

/// A Mac with one Xcode, so that a test does not depend on the Xcodes of this one.
func placesWithAnXcode() throws -> XcodePlaces {
    let places = XcodePlaces(links: [], applications: try engineTemporaryDirectory())
    try xcode(places.applications + "/Xcode.app")
    return places
}

/// Keeps the DEVELOPER_DIR of every command.
private final class DeveloperRunner: CommandRunning, @unchecked Sendable {
    let calls = LockedBox<[(command: String, developer: String?)]>([])
    let answer: @Sendable (String, [String]) -> ProcessResult?
    init(_ answer: @escaping @Sendable (String, [String]) -> ProcessResult? = { _, _ in nil }) { self.answer = answer }
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        calls.update { $0.append((([executable] + arguments).joined(separator: " "), environment["DEVELOPER_DIR"])) }
        return answer(executable, arguments) ?? ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

private func ok(_ text: String) -> ProcessResult { ProcessResult(exitCode: 0, stdout: text, stderr: "") }

/// A Mac with its own selection and /Applications.
private struct Mac {
    let config: StorageConfig
    let places: XcodePlaces
    var apps: String { places.applications }

    init(_ ids: [String]? = ["archives"], uuid: String? = nil) throws {
        let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        let links = try engineTemporaryDirectory()
        config = c
        places = XcodePlaces(links: [links + "/developer_dir", links + "/xcode_select_link"], applications: try engineTemporaryDirectory())
        if let ids { try save(ids, uuid: uuid ?? "local:" + c.root) }
    }

    func save(_ ids: [String], uuid: String, root: String? = nil) throws {
        try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: root ?? config.root, volumeUUID: uuid, components: ids),
                                      config: config, fileManager: .default)
    }

    func realUUID() throws -> String {
        try #require(try URL(fileURLWithPath: config.root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
    }

    func select(_ folder: String, link: Int = 1) throws {
        try? FileManager.default.removeItem(atPath: places.links[link])
        try FileManager.default.createSymbolicLink(atPath: places.links[link], withDestinationPath: folder)
    }

    func found(_ environment: [String: String] = [:]) -> String? {
        LocalXcode.developerFolder(config: config, runner: DeveloperRunner(), environment: environment, places: places)
    }

    func tool(_ runner: CommandRunning = EngineRunner(), _ environment: [String: String] = [:],
              attached: @escaping (String, [String], [String: String]) throws -> Int32 = { _, _, _ in 0 }) -> XcodesCompatibilityActions {
        var tool = XcodesCompatibilityActions(runner: runner, environment: environment, attached: attached)
        tool.places = places
        return tool
    }
}

private func developer(_ app: String) -> String { app + "/Contents/Developer" }

// MARK: - 1. the Xcode for the commands of this tool

@Test func theDeveloperFolderIsFoundInTheOrderOfMacOS() throws {
    let mac = try Mac()
    try mac.save(["archives"], uuid: mac.realUUID())
    try mac.select(tools, link: 0)
    try mac.select(tools, link: 1)
    #expect(mac.found() == nil && mac.found(["DEVELOPER_DIR": tools]) == nil)
    // From the last place to the first. Each one wins over all before it.
    for (name, version) in [("Xcode 9.app", "26.4"), ("Xcode.app", "26.10")] {
        try xcode(mac.config.xcodeRoot + "/" + name, version: version)
        #expect(mac.found() == developer(mac.config.xcodeRoot + "/" + name))
    }
    for (name, version) in [("Xcode-26.9.app", "26.9"), ("Xcode-26.10.app", "26.10")] {
        try xcode(mac.apps + "/" + name, version: version)
        #expect(mac.found() == developer(mac.apps + "/" + name))
    }
    try xcode(mac.apps + "/Xcode.app", version: "16")
    #expect(mac.found() == developer(mac.apps + "/Xcode.app"))
    for (name, link) in [("B.app", 1), ("A.app", 0)] {
        try xcode(mac.config.home + "/" + name)
        try mac.select(developer(mac.config.home + "/" + name), link: link)
        #expect(mac.found() == developer(mac.config.home + "/" + name))
    }
    let own = mac.config.home + "/Own.app"
    try xcode(own)
    // Apple takes the app too.
    for value in [developer(own), own] { #expect(mac.found(["DEVELOPER_DIR": value]) == developer(own)) }
    for value in ["", tools, "/Volumes/gone/Xcode.app"] { #expect(mac.found(["DEVELOPER_DIR": value]) == developer(mac.config.home + "/A.app")) }
}

@Test func anXcodeOnAnotherDiskIsNotUsed() throws {
    let mac = try Mac()
    try xcode(mac.config.xcodeRoot + "/Xcode.app")
    try mac.save(["archives"], uuid: mac.realUUID())
    #expect(mac.found() == developer(mac.config.xcodeRoot + "/Xcode.app"))
    try mac.save(["archives"], uuid: "OTHER-DISK")
    #expect(mac.found() == nil)
    // The image of the Xcode apps is not mounted, so the folder is an empty one of this Mac.
    try mac.save(["archives", "xcode-apps"], uuid: mac.realUUID())
    try xcode(mac.config.appMount + "/Xcode.app")
    #expect(mac.found() == nil)
}

@Test func everySimCommandUsesTheXcodeThatIsThere() throws {
    let mac = try Mac(nil)
    try mac.select(tools)
    let app = mac.apps + "/Xcode-27.app"
    try xcode(app)
    let id = "66666666-7777-8888-9999-000000000000"
    let runner = DeveloperRunner { _, args in
        if args == ["simctl", "list", "devices", "-j"] { return ok(#"{"devices":{}}"#) }
        if args.starts(with: ["simctl", "create"]) { return ok(id) }
        return args.contains("spawn") ? ok("responsive") : nil
    }
    let sim = try SimulatorActions.installed(home: mac.config.home, runner: runner, environment: [:], places: mac.places)
    _ = try sim.listRuntimes()
    _ = try sim.listDevices(availableOnly: true)
    _ = try sim.reset(name: "A", deviceType: "B", runtime: "C", boot: true, verify: true, bootTimeoutSeconds: 1, screenshotPath: "/tmp/x.png")
    _ = try sim.open(name: nil, udid: id, bootTimeoutSeconds: 1)
    let simctl = runner.calls.value.filter { $0.command.hasPrefix("/usr/bin/xcrun simctl") }
    #expect(simctl.count == 10)
    for call in simctl { #expect(call.developer == developer(app), "\(call.command)") }
    #expect(!runner.calls.value.contains { $0.command.contains("xcode-select") })
}

@Test func aSimCommandWithoutAnXcodeSaysSoInOneLine() throws {
    let mac = try Mac(nil)
    try mac.select(tools)
    let runner = DeveloperRunner()
    let sim = try SimulatorActions.installed(home: mac.config.home, runner: runner, environment: [:], places: mac.places)
    let error = #expect(throws: CommandError.self) { try sim.listRuntimes() }
    #expect(error?.message.contains("Connect the SSD") == true && error?.message.contains("Xcode") == true && error?.message.contains("\n") == false)
    #expect(runner.calls.value.isEmpty)
}

@Test func theRuntimeDownloadUsesTheXcodeThatIsThere() throws {
    let mac = try Mac()
    try mac.select(tools)
    let started = LockedBox<[String?]>([])
    let tool = mac.tool { _, args, env in
        started.update { $0.append(env["DEVELOPER_DIR"]) }
        try Data().write(to: URL(fileURLWithPath: args[3] + "/iOS.dmg"))
        return 0
    }
    func download(dryRun: Bool = false) throws -> String {
        try tool.download("iOS 26.0", config: mac.config, runtime: true, dryRun: dryRun, freeBytes: { _ in .max }).joined(separator: "\n")
    }
    for dryRun in [true, false] {
        let error = #expect(throws: CommandError.self) { try download(dryRun: dryRun) }
        #expect(error?.message.contains("No Xcode") == true)
    }
    #expect(started.value.isEmpty && !FileManager.default.fileExists(atPath: mac.config.runtimeInstallers))
    let app = mac.apps + "/Xcode-27.app"
    try xcode(app)
    let text = try download()
    #expect(started.value == [developer(app)])
    // The printed commands run as they are, also with the Command Line Tools selected.
    for command in ["xcrun simctl runtime list", "xcrun simctl runtime delete ID", "xcodebuild -importPlatform"] {
        #expect(text.contains("DEVELOPER_DIR=\(developer(app).shellQuoted) \(command)"), "\(command)\n\(text)")
    }
    try mac.select(developer(app))
    #expect(try !download().contains("DEVELOPER_DIR="))
}

@Test func theSelectionIsReadFromBothLinks() throws {
    let mac = try Mac()
    try mac.select("/Volumes/gone/B.app/Contents/Developer", link: 1)
    #expect(WrapperRunner.selectedXcode(environment: [:], links: mac.places.links) == "/Volumes/gone/B.app/Contents/Developer")
    try mac.select("/Volumes/gone/A.app/Contents/Developer", link: 0)
    #expect(WrapperRunner.selectedXcode(environment: [:], links: mac.places.links) == "/Volumes/gone/A.app/Contents/Developer")
    #expect(WrapperRunner.missingXcode(environment: [:], links: mac.places.links)?.contains("/Volumes/gone/A.app") == true)
}

// MARK: - 2. the other source of runtimes

/// Setup prints the way before it adds the components, and the user runs it after.
@Test(arguments: [([], false), (["test-devices"], false), (["test-devices"], true)] as [([String], Bool)])
func theWayToTheOtherRuntimesKeepsWhatWasAddedMeanwhile(_ added: [String], _ installersStayHere: Bool) throws {
    let world = try ComponentWorld()
    let c = world.config
    let image = c.runtimeInstallers + "/Runtime.dmg"
    try FileManager.default.removeItem(atPath: image)
    try "image".write(toFile: image, atomically: true, encoding: .utf8)
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["runtimes"]))
    let pins = ["archives", "previews", "derived-data", "runtime-image"] + (installersStayHere ? ["runtime-installers"] : [])
    try MountLifecycleFiles.write(configuration: try #require(world.saved()).with(pinned: pins), config: c, fileManager: .default)
    let notes = world.actions.pinnedNotes(["runtime-image"], config: c, saved: world.saved()).joined(separator: "\n")
    let line = try #require(notes.split(separator: "\n").first { $0.contains("To move runtime-image to the SSD: ") })
    if !added.isEmpty { _ = try world.install(ComponentRequest(profile: .yolo, only: added)) }

    let steps = try #require(line.components(separatedBy: "to the SSD: ").last).components(separatedBy: ", then ")
    #expect(!line.contains("--unload"), "\(line)")
    for step in steps {
        var words = step.split(separator: " ").map { $0.trimmingCharacters(in: ["'"]) }
        try #require(words.prefix(2) == ["macos-offload", "mounts"] && words.count > 2, "\(step)")
        func value(_ option: String) -> String? { words.firstIndex(of: option).map { words[$0 + 1] } }
        #expect(value("--home") == c.home)
        let request = try ComponentRequest.parse(profile: value("--profile"), only: value("--only"), except: nil)
        words.removeFirst(2)
        if words[0] == "uninstall", request.isEmpty {
            _ = try world.actions.uninstall(config: c, scope: .user, unload: true, dryRun: false)
        } else if words[0] == "uninstall" {
            _ = try world.actions.uninstall(components: request, config: c, dryRun: false)
        } else if !step.contains("--only runtime-image") {
            _ = try world.install(request)
        } else {
            // A mount in memory is not read-only, and only that stops the last step here.
            let stop = #expect(throws: CommandError.self) { try world.install(request) }
            #expect(stop?.message.contains("expected a read-only runtime mount") == true, "\(stop?.message ?? "")")
        }
        let components: [String] = world.saved()?.components ?? []
        let kept: [String] = world.saved()?.pinned ?? []
        #expect(added.allSatisfy(components.contains), "\(step)")
        #expect(["archives", "previews", "derived-data"].allSatisfy(kept.contains), "\(step)")
    }
    #expect(world.attached == added)
    // The user kept the installers on this Mac before, so the last step puts that back.
    #expect(world.saved()?.components?.contains("runtime-installers") == !installersStayHere)
    #expect(world.saved()?.pinned?.contains("runtime-installers") == installersStayHere)
}

// MARK: - 3 and 11. the login value

/// launchctl with one value, and the rest as the engine makes it up.
private func login(_ value: LockedBox<String>, _ more: @escaping EngineRunner.Handler = { _, _ in nil }) -> EngineRunner {
    EngineRunner { exe, args in
        guard exe == "/bin/launchctl" else { return more(exe, args) }
        if args.first == "getenv" { return ok(value.value) }
        if args.first == "setenv" { value.update { $0 = args.last ?? "" } }
        if args.first == "unsetenv" { value.update { $0 = "" } }
        return nil
    }
}

@Test func theLoginValueIsNeverSetOnAnotherDisk() throws {
    let mac = try Mac(["archives"], uuid: "OTHER-DISK")
    let c = mac.config
    try FileManager.default.createDirectory(atPath: c.xcodeRoot, withIntermediateDirectories: true)
    let value = LockedBox("")
    let runner = login(value)
    let error = #expect(throws: CommandError.self) { try mac.tool(runner).installEnvironment(directory: c.xcodeRoot, config: c, dryRun: false) }
    #expect(error?.exitCode == 69 && error?.message.contains("Connect") == true)
    #expect(value.value.isEmpty)

    try mac.save(["archives"], uuid: "local:" + c.root)
    _ = try mac.tool(runner).installEnvironment(directory: c.xcodeRoot, config: c, dryRun: false)
    #expect(value.value == c.xcodeRoot)
    let settings = XcodesSettings(config: c, runner: runner)
    try settings.refresh()
    #expect(value.value == c.xcodeRoot)
    try mac.save(["archives"], uuid: "OTHER-DISK")
    try settings.refresh()
    #expect(value.value.isEmpty)
}

@Test func theLoginValueWaitsForTheImageOfTheXcodeApps() throws {
    let mac = try Mac(["archives", "xcode-apps"])
    let c = mac.config
    try FileManager.default.createDirectory(atPath: c.appMount, withIntermediateDirectories: true)
    let value = LockedBox("")
    let runner = login(value)
    #expect(throws: CommandError.self) { try mac.tool(runner).installEnvironment(directory: c.appMount, config: c, dryRun: false) }
    #expect(value.value.isEmpty)

    let state = LiveState()
    let image = try #require(Components.mounts(ids: ["xcode-apps"], config: c).first)
    let settings = XcodesSettings(config: c, runner: runner, state: state)
    _ = try settings.configure(shell: false, app: false, dryRun: false)
    #expect(value.value == c.appMount)
    try settings.refresh()
    #expect(value.value.isEmpty)
    state.attach(image)
    try settings.refresh()
    #expect(value.value == c.appMount)
}

@Test func theDryRunOfTheLoginValueStopsWhereTheRealRunStops() throws {
    let mac = try Mac(nil)
    let c = mac.config
    try FileManager.default.createDirectory(atPath: c.xcodeRoot, withIntermediateDirectories: true)
    let value = LockedBox("")
    func message(_ directory: String, dryRun: Bool) -> String? {
        #expect(throws: CommandError.self) { try mac.tool(login(value)).installEnvironment(directory: directory, config: c, dryRun: dryRun) }?.message
    }
    for directory in [c.xcodeRoot, c.home + "/none"] {
        let real = message(directory, dryRun: false)
        #expect(real != nil && message(directory, dryRun: true) == real, "\(directory)")
    }
    try mac.save(["archives"], uuid: "OTHER-DISK")
    #expect(message(c.xcodeRoot, dryRun: true) == message(c.xcodeRoot, dryRun: false))
    #expect(value.value.isEmpty)
}

@Test func theLoginValueFollowsARenamedSSD() throws {
    let mac = try Mac(nil)
    let volume = mac.config.root
    let given = mac.config.replacingRoot(volume + "/offload")
    let old = "/Volumes/macos-offload-test-gone-\(UUID().uuidString)/offload"
    try FileManager.default.createDirectory(atPath: given.xcodeRoot, withIntermediateDirectories: true)
    try mac.save(["archives"], uuid: "AAAA-1111", root: old)
    let value = LockedBox("")
    let runner = login(value) { exe, args in
        guard exe == "/usr/sbin/diskutil", args.first == "info" else { return nil }
        return diskInfo(args.last == "AAAA-1111" ? ["VolumeUUID": "AAAA-1111", "MountPoint": volume] : ["VolumeUUID": "AAAA-1111"])
    }
    let tool = mac.tool(runner)
    // Named by the user, and as the saved install names it.
    for place in [given, given.replacingRoot(old)] {
        for dryRun in [true, false] {
            let lines = try tool.installEnvironment(directory: place.xcodeRoot, config: place, dryRun: dryRun)
            #expect(lines.contains("export XCODES_DIRECTORY=\(given.xcodeRoot.shellQuoted)"), "\(lines)")
        }
        #expect(value.value == given.xcodeRoot)
    }
    // Set before the rename.
    value.update { $0 = "" }
    try FileManager.default.removeItem(atPath: given.applicationSupportDirectory + "/xcodes-settings.json")
    _ = try XcodesSettings(config: given.replacingRoot(old), runner: runner).configure(shell: false, app: false, dryRun: false)
    _ = try tool.installEnvironment(directory: given.xcodeRoot, config: given, dryRun: false)
    #expect(value.value == given.xcodeRoot)
}

// MARK: - 4 and 10. xcodes doctor

private let toolLabels = ["xcrun resolves xcodebuild", "xcodebuild responds", "simctl runtimes", "simctl devices responds"]

/// Apple's tools fail unless DEVELOPER_DIR names an Xcode, as with the Command Line Tools selected.
private final class ToolsSelected: CommandRunning, @unchecked Sendable {
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        if executable == "/usr/bin/xcode-select" { return ok((environment["DEVELOPER_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? tools) + "\n") }
        guard ["/usr/bin/xcrun", "/usr/bin/xcodebuild"].contains(executable) else { return ok("") }
        return environment["DEVELOPER_DIR"]?.hasSuffix(".app/Contents/Developer") == true ? ok("com.apple.CoreSimulator.SimRuntime.iOS")
            : ProcessResult(exitCode: 72, stdout: "", stderr: "unable to find utility")
    }
}

@Test func xcodesDoctorPassesWithTheCommandLineToolsSelected() throws {
    let mac = try Mac()
    try mac.select(tools)
    func checks() -> [DoctorCheck] { mac.tool(ToolsSelected()).doctor(config: mac.config, requireXcodes: false, strict: false).checks }
    let none = checks()
    #expect(!none.contains { check in check.status == .fail && toolLabels.contains { check.label.hasPrefix($0) } })
    #expect(none.filter { $0.status == .warn && $0.label.contains("No Xcode") }.count == 1)
    try xcode(mac.apps + "/Xcode-27.app")
    let one = checks()
    for label in toolLabels { #expect(one.contains { $0.status == .pass && $0.label.hasPrefix(label) }, "\(label)") }
    #expect(!one.contains { $0.label.contains("No Xcode") })
}

/// xcode-select -p prints DEVELOPER_DIR when it is set.
private struct SelectRunner: CommandRunning {
    let variable: String
    let selected: String
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        guard executable == "/usr/bin/xcode-select" else { return ok("") }
        let folder = environment["DEVELOPER_DIR"] ?? variable
        return ok((folder.isEmpty ? selected : folder) + "\n")
    }
}

@Test func aDeveloperDirOnTheSSDGetsItsOwnAdvice() throws {
    let mac = try Mac()
    let folder = developer(mac.config.xcodeRoot + "/Xcode.app")
    try xcode(mac.config.xcodeRoot + "/Xcode.app")
    let tool = mac.tool(SelectRunner(variable: folder, selected: tools), ["DEVELOPER_DIR": folder])
    let warning = try #require(tool.selectionWarning(mac.config)?.humanLine)
    let notice = try #require(tool.selectionNotice(mac.config))
    for text in [warning, notice] { #expect(text.contains("unset DEVELOPER_DIR") && !text.contains("xcode-select") && text.contains(folder), "\(text)") }
    let report = tool.doctor(config: mac.config, requireXcodes: false, strict: false).checks
    #expect(report.contains { $0.humanLine == warning } && !report.contains { $0.humanLine.contains("sudo xcode-select") })
    #expect(report.contains { $0.status == .pass && $0.label == "xcode-select keeps internal tools available" })
    // Both are on the SSD.
    let both = try #require(mac.tool(SelectRunner(variable: folder, selected: folder), ["DEVELOPER_DIR": folder]).selectionNotice(mac.config))
    #expect(both.contains("unset DEVELOPER_DIR") && both.contains("sudo xcode-select -s "))
}

// MARK: - 6. the Xcode of this Mac behind a selection that is gone

@Test func theXcodeOfThisMacServesWhenTheSelectionIsGone() throws {
    let mac = try Mac()
    let c = mac.config
    let here = mac.apps + "/Xcode.app"
    try xcode(here)
    func plan(_ kind: WrapperKind, _ arguments: [String], selected: String?, away: Bool, environment: [String: String] = [:]) -> WrapperPlan {
        WrapperRunner.plan(kind, arguments: arguments, config: c, environment: environment, mounts: Components.mounts(ids: ["xcode-apps"], config: c),
                           selectedXcode: { selected }, managedXcodes: { _ in [c.appMount + "/Xcode-27.app"] }, applications: mac.apps) {
            guard !away else { throw CommandError("\(MountActions.rootUnavailable): \(c.root)", exitCode: 69) }
            return c
        }
    }
    let gone = "/Volumes/gone/Xcode.app/Contents/Developer"
    let commands: [(WrapperKind, [String])] = [(.xcodebuild, ["-version"]), (.xcodebuild, ["-list"]), (.xcodebuild, ["-scheme", "A", "-derivedDataPath", "/tmp/x"]),
                                               (.xcrun, ["xcodebuild", "-list"]), (.simctl, ["list"])]
    for away in [true, false] {
        for (kind, arguments) in commands {
            for selected in [gone, nil] {
                guard case .exec(_, _, let added, _) = plan(kind, arguments, selected: selected, away: away) else {
                    Issue.record("refused \(arguments), selected \(selected ?? "nothing"), away \(away)")
                    continue
                }
                // macOS finds it without a selection. One that is gone stops xcrun.
                #expect(added["DEVELOPER_DIR"] == (selected == nil ? nil : developer(here)), "\(arguments) \(away)")
            }
        }
    }
    // The user's own variable is not replaced.
    guard case .refuse(let text, 69) = plan(.xcodebuild, ["-list"], selected: gone, away: true, environment: ["DEVELOPER_DIR": gone]) else {
        Issue.record("started")
        return
    }
    #expect(text.contains("unset DEVELOPER_DIR"))
}

/// The selected Xcode is in the image, which the wrapper itself mounts.
@Test func theSelectedXcodeServesWhenTheWrapperMountsIt() throws {
    let commands: [(WrapperKind, [String])] = [(.xcodebuild, ["-list"]), (.xcodebuild, ["-scheme", "A", "build"]),
                                               (.xcrun, ["xcodebuild", "-list"]), (.simctl, ["list"])]
    for hasLocal in [true, false] {
        for (kind, arguments) in commands {
            for fails in [false, true] {
                let mac = try Mac()
                let c = mac.config
                if hasLocal { try xcode(mac.apps + "/Xcode.app") }
                let selected = c.appMount + "/Xcode-27.app"
                let plan = WrapperRunner.plan(
                    kind, arguments: arguments, config: c, environment: [:], mounts: Components.mounts(ids: ["xcode-apps", "devices"], config: c),
                    selectedXcode: { developer(selected) }, managedXcodes: { _ in [c.appMount + "/Xcode-26.app", selected] }, applications: mac.apps
                ) {
                    try xcode(selected)
                    // Another image of the same install.
                    if fails { throw CommandError("archives is busy", exitCode: 75) }
                    return c
                }
                if case .refuse(_, 75) = plan, fails { continue }
                guard case .exec(_, _, let added, _) = plan else {
                    Issue.record("refused \(arguments), local \(hasLocal), fails \(fails): \(plan)")
                    continue
                }
                #expect(added["DEVELOPER_DIR"] == nil, "\(arguments), local \(hasLocal), fails \(fails)")
            }
        }
    }
}

// MARK: - 7 and 9. runtime-download

private func downloading(_ mac: Mac, writes names: [String], free: @escaping (String) -> Int64 = { _ in .max }, dryRun: Bool = false,
                         started: LockedBox<Int> = LockedBox(0)) throws -> String {
    try xcode(mac.apps + "/Xcode.app")
    return try mac.tool { _, args, _ in
        started.update { $0 += 1 }
        for name in names {
            let file = URL(fileURLWithPath: args[3] + "/" + name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        return 0
    }.download("iOS 26.0", config: mac.config, runtime: true, dryRun: dryRun, freeBytes: { free($0) }).joined(separator: "\n")
}

@Test func aRuntimeDownloadWithoutAnInstallerIsAnError() throws {
    for names in [["iOS.exportedBundle/Info.plist", "notes.txt"], ["iOS.exportedBundle/A.dmg", "iOS.exportedBundle/B.dmg"], []] {
        let mac = try Mac()
        let error = #expect(throws: CommandError.self) { try downloading(mac, writes: names) }
        let text = error?.message ?? ""
        #expect(text.contains("no installer") && text.contains(mac.config.runtimeInstallers), "\(text)")
        #expect(text.contains("Xcode > Settings > Components") && !text.contains("-importPlatform"), "\(text)")
        for name in names { #expect(text.contains(name.split(separator: "/")[0]), "\(name)") }
    }
    let text = try downloading(try Mac(), writes: ["iOS.dmg", "notes.txt"])
    #expect(text.contains("notes.txt") && text.contains("/iOS.dmg"))
    #expect(text.components(separatedBy: "-importPlatform").count == 3, "one for the .dmg and one in the general hint")
}

/// Since Xcode 26, Apple's tool writes a folder with the image somewhere inside.
@Test func aRuntimeDownloadFindsTheImageInTheFolderThatXcodeWrites() throws {
    let bundle = "iphonesimulator_26.0_23A1.exportedBundle", image = bundle + "/AssetData/Restore/Apple.dmg"
    let text = try downloading(try Mac(), writes: [image, bundle + "/Info.plist"])
    #expect(text.contains("runtime-import ") && text.contains("/" + image), "\(text)")
    #expect(!text.contains("not an installer"), "\(text)")
}

@Test func aRuntimeDownloadChecksTheSpaceOfThisMac() throws {
    let mac = try Mac()
    let started = LockedBox(0)
    for dryRun in [true, false] {
        let error = #expect(throws: CommandError.self) {
            try downloading(mac, writes: ["iOS.dmg"], free: { $0.hasPrefix(mac.config.root) ? .max : 1 << 30 }, dryRun: dryRun, started: started)
        }
        #expect(error?.exitCode == 73 && error?.message.contains("may also install the runtime on this Mac") == true)
    }
    #expect(started.value == 0)
    for dryRun in [true, false] {
        #expect(try downloading(mac, writes: ["iOS.dmg"], dryRun: dryRun).contains("may also install the runtime on this Mac"))
    }
}

@Test func theRuntimeDeleteHintStartsWithADryRun() throws {
    let text = try downloading(try Mac(), writes: ["iOS.dmg"])
    let dry = try #require(text.range(of: "xcrun simctl runtime delete ID --dry-run"), "\(text)")
    let real = try #require(text.range(of: "xcrun simctl runtime delete ID", range: dry.upperBound..<text.endIndex))
    #expect(!text[real.upperBound...].hasPrefix(" --dry-run"))
}

// MARK: - 8. the archives folder set in Xcode

@Test func anArchiveFollowsTheFolderSetInXcode() throws {
    let c = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/someone")
    func plan(_ arguments: [String], archives: String?, ids: [String] = ["archives"]) -> WrapperPlan {
        WrapperRunner.plan(.xcodebuild, arguments: arguments, config: c, environment: [:], mounts: Components.mounts(ids: ids, config: c),
                           customArchives: { archives }) { throw CommandError("\(MountActions.rootUnavailable): \(c.root)", exitCode: 69) }
    }
    func isStarted(_ plan: WrapperPlan) -> Bool { if case .exec = plan { true } else { false } }
    let archive = ["-scheme", "A", "-derivedDataPath", "/tmp/x", "archive"]
    #expect(isStarted(plan(archive, archives: "/Users/someone/MyArchives")))
    #expect(!isStarted(plan(archive, archives: nil)))
    #expect(!isStarted(plan(archive, archives: c.root + "/MyArchives", ids: ["derived-data"])))
    #expect(isStarted(plan(archive + ["-archivePath", "/tmp/A.xcarchive"], archives: c.root + "/MyArchives")))
    // DerivedData still decides on its own.
    #expect(!isStarted(plan(["-scheme", "A", "archive"], archives: "/Users/someone/MyArchives", ids: ["archives", "derived-data"])))

    let runner = EngineRunner { _, _ in ok("~/MyArchives\n") }
    let home = StorageConfig(root: "/x", home: NSHomeDirectory())
    #expect(WrapperRunner(runner: runner).customArchives(archive, config: home) == NSHomeDirectory() + "/MyArchives")
    #expect(runner.commands == ["/usr/bin/defaults read com.apple.dt.Xcode IDECustomDistributionArchivesLocation"])
}

// MARK: - our own simctl calls of an eject, a move and the agent

/// Keeps the environment of simctl, and gives everything else to the runner of the world.
private final class SimctlRunner: CommandRunning, @unchecked Sendable {
    let world: ComponentWorld
    let developers = LockedBox<[String?]>([])
    init(_ world: ComponentWorld) { self.world = world }
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        if executable == "/usr/bin/xcrun" { developers.update { $0.append(environment["DEVELOPER_DIR"]) } }
        return try world.runner.run(executable, arguments: arguments, environment: environment)
    }
}

private func simulatorWorld(_ processes: LockedBox<[(Int, String)]>) throws -> (world: ComponentWorld, runner: SimctlRunner) {
    let world = try ComponentWorld { exe, args in
        if exe == "/bin/ps" {
            return ok(processes.value.map { "\(getuid()) \($0.0) \($0.1)" }.joined(separator: "\n"))
        }
        guard exe == "/usr/bin/xcrun" else { return nil }
        return ok(args.contains("runtimes") ? #"{"runtimes":[]}"# : #"{"devices":{}}"#)
    }
    _ = try world.install(ComponentRequest(only: ["devices"]))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: world.config.deviceMount)
    FileManager.default.createFile(atPath: world.config.deviceMount + "/device_set.plist", contents: Data())
    return (world, SimctlRunner(world))
}

@Test func simctlOfTheAgentAndOfAMoveRunsWithTheXcodeOfThisMac() throws {
    let (world, runner) = try simulatorWorld(LockedBox([(111, "/bin/test")]))
    let places = try placesWithAnXcode()
    var actions = MountActions(runner: runner, state: world.state, probe: StaticMountProbe(dead: []))
    actions.xcodes = places
    let set = world.config.deviceMount
    let mounts = try ManagedMounts.installed(config: world.config)
    let prep = actions.preparation(world.config, mounts: mounts)
    try prep.requireShutdown(at: set)
    try prep.stopSimulators(at: set)
    try AgentLifecycle(config: world.config, actions: actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer())).reconcile()
    #expect(runner.developers.value.count == 3)
    #expect(Set(runner.developers.value) == [places.applications + "/Xcode.app/Contents/Developer"])
}

@Test func withoutAnXcodeNoSimulatorRuns() throws {
    let processes = LockedBox([(111, "/bin/test")])
    let (world, runner) = try simulatorWorld(processes)
    var actions = MountActions(runner: runner, state: world.state, probe: StaticMountProbe(dead: []))
    actions.xcodes = XcodePlaces(links: [], applications: try engineTemporaryDirectory())
    let prep = actions.preparation(world.config, mounts: try ManagedMounts.installed(config: world.config))
    let set = world.config.deviceMount
    try prep.requireShutdown(at: set)
    try prep.stopSimulators(at: set)
    #expect(runner.developers.value.isEmpty, "macOS would offer to install its tools")

    // Somebody removed the Xcode while its simulators ran.
    processes.update { $0 = [(70, "launchd_sim")] }
    let error = #expect(throws: CommandError.self) { try prep.requireShutdown(at: set) }
    #expect(error?.exitCode == 75 && error?.message.contains("simulator") == true)
}
