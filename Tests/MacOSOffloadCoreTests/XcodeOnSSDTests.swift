import Foundation
import Testing
@testable import MacOSOffloadCore

private let tools = "/Library/Developer/CommandLineTools"
private let hasTools = FileManager.default.fileExists(atPath: tools + "/usr/bin/git")

private func xcode(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: path + "/Contents/Developer", withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27", "CFBundleVersion": "27000"]
    try PropertyListEncoder().encode(info).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
}

private struct Lab {
    let config: StorageConfig
    let applications: String

    /// `real` is for the wrappers, which ask the system. The made-up diskutil answers "local:".
    init(_ ids: [String]? = ["archives", "xcode-apps"], real: Bool = false) throws {
        config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        applications = try engineTemporaryDirectory()
        guard let ids else { return }
        let uuid = try real ? #require(try URL(fileURLWithPath: config.root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
            : "local:" + config.root
        try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: uuid, components: ids), config: config, fileManager: .default)
    }

    func plan(_ kind: WrapperKind, _ arguments: [String], selected: String? = tools, found: [String] = [], environment: [String: String] = [:],
              away: Bool = false, ids: [String] = ["archives", "xcode-apps"]) -> WrapperPlan {
        WrapperRunner.plan(kind, arguments: arguments, config: config, environment: environment, mounts: Components.mounts(ids: ids, config: config),
                           selectedXcode: { selected }, managedXcodes: { _ in found }, applications: applications) {
            guard !away else { throw CommandError("\(MountActions.rootUnavailable): \(config.root)", exitCode: 69) }
            return config
        }
    }
}

private func developer(_ plan: WrapperPlan) -> String? {
    guard case .exec(_, _, let environment, _) = plan else { Issue.record("\(plan)"); return nil }
    return environment["DEVELOPER_DIR"]
}

// MARK: - DEVELOPER_DIR for one command

@Test(.enabled(if: hasTools)) func theOnlyXcodeOnTheSSDServesOneCommand() throws {
    let lab = try Lab()
    let app = lab.config.appMount + "/Xcode.app"
    let needs: [(WrapperKind, [String])] = [
        (.xcodebuild, ["-version"]), (.xcodebuild, ["-scheme", "App", "build"]), (.simctl, ["list"]), (.simctl, ["help"]),
        (.xcrun, ["simctl", "list"]), (.xcrun, ["xcodebuild", "-version"]), (.xcrun, ["-f", "xcodebuild"]), (.xcrun, ["--find", "simctl"]),
        (.xcrun, ["--sdk", "iphoneos", "xcodebuild", "-version"])
    ]
    // The same compiler with and without the disk.
    let others = [["--sdk", "iphoneos", "clang", "a.c"], ["--sdk", "iphoneos", "swiftc", "a.swift"], ["--sdk", "iphoneos", "--show-sdk-path"],
                  ["--sdk", "iphoneos", "-f", "clang"], ["actool"], ["swift", "build"]]
    // A selected folder that is gone counts as none.
    for selected in [tools, tools + "/", "/Volumes/gone/Xcode.app/Contents/Developer", nil] {
        for (kind, arguments) in needs {
            #expect(developer(lab.plan(kind, arguments, selected: selected, found: [app])) == app + "/Contents/Developer", "\(kind) \(arguments)")
        }
        for arguments in others {
            #expect(developer(lab.plan(.xcrun, arguments, selected: selected, found: [app])) == nil, "\(arguments)")
        }
    }
    let build = lab.plan(.xcodebuild, ["-scheme", "App"], found: [app])
    guard case .exec(_, _, let added, _) = build else { return }
    #expect(added["NSUnbufferedIO"] == "YES" && added["TMPDIR"] != nil)
}

@Test(.enabled(if: hasTools)) func whatThisMacCanDoAloneNeverUsesTheSSD() throws {
    let lab = try Lab()
    let app = lab.config.appMount + "/Xcode.app"
    for arguments in [["git", "status"], ["clang", "a.c"], ["--sdk", "macosx", "clang", "a.c"], ["--version"], ["--show-sdk-path"], ["-f", "git"], ["/bin/ls"]] {
        #expect(developer(lab.plan(.xcrun, arguments, found: [app])) == nil, "\(arguments)")
    }
    let here = lab.applications + "/Xcode.app"
    try xcode(here)
    // The choice of the user wins, and so does an Xcode on this Mac.
    #expect(developer(lab.plan(.xcodebuild, ["-version"], found: [app], environment: ["DEVELOPER_DIR": tools])) == nil)
    #expect(developer(lab.plan(.xcodebuild, ["-version"], found: [app], environment: [WrapperRunner.bypassVariable: "1"])) == nil)
    #expect(developer(lab.plan(.xcodebuild, ["-version"], selected: here + "/Contents/Developer", found: [app])) == nil)
    // Without a selection Apple's tools use this one.
    #expect(developer(lab.plan(.xcodebuild, ["-version"], selected: nil, found: [app])) == nil)
    #expect(developer(lab.plan(.xcodebuild, ["-version"], found: [])) == nil)
}

@Test(.enabled(if: hasTools)) func severalXcodesAreNamedWithACommandThatRuns() throws {
    let lab = try Lab(["archives"])
    let c = lab.config
    let apps = ["Xcode 26.app", "Xcode-27.app"].map { c.xcodeRoot + "/" + $0 }
    try apps.forEach(xcode)
    for (kind, arguments, name) in [(WrapperKind.xcodebuild, ["-scheme", "My App", "build"], "xcodebuild"), (.simctl, ["list"], "simctl"), (.xcrun, ["simctl", "list"], "simctl")] {
        guard case .refuse(let message, 72) = lab.plan(kind, arguments, found: apps) else { Issue.record("\(arguments)"); continue }
        #expect(message.contains("Xcode 26.app") && message.contains("Xcode-27.app") && message.contains(name + " was not started"))
        #expect(!message.contains("sudo"))
        let commands = message.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("macos-offload ") }
        #expect(commands.count == 2)
        let started = LockedBox<[(String, [String], String?)]>([])
        let tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": "/usr/bin:/bin"]) { exe, args, env in
            started.update { $0.append((exe, args, env["DEVELOPER_DIR"])) }
            return 0
        }
        for command in commands {
            // The shell splits the printed line, as it does for the user.
            let words = try SystemCommandRunner().run("/bin/zsh", arguments: ["-fc", "macos-offload() { printf '%s\\n' \"$@\"; }; " + command], environment: [:])
                .stdout.split(separator: "\n").map(String.init)
            let split = try #require(words.firstIndex(of: "--"))
            #expect(words.prefix(2) == ["xcodes", "run"] && words[3..<split] == ["--home", c.home])
            try tool.run(words[2], command: Array(words[(split + 1)...]), config: c)
        }
        #expect(started.value.map(\.2) == apps.map { $0 + "/Contents/Developer" })
        for call in started.value {
            #expect(call.0 == (kind == .xcodebuild ? "/usr/bin/xcodebuild" : "/usr/bin/xcrun"))
            #expect(Array(call.1.suffix(arguments.count)) == arguments)
        }
    }
    // xcrun also finds tools on PATH, so it only gets a line. Other tools are left alone.
    for (arguments, isXcodeTool) in [(["-f", "xcodebuild"], true), (["actool"], false)] {
        guard case .exec(_, _, let added, let line) = lab.plan(.xcrun, arguments, found: apps) else { Issue.record("refused"); return }
        #expect(added["DEVELOPER_DIR"] == nil && line?.contains("\n") != true)
        let isHinted: Bool = line?.contains("macos-offload xcodes run") ?? false
        #expect(isHinted == isXcodeTool, "\(arguments)")
    }
}

@Test func theManagedXcodesComeOnlyFromTheRightDisk() throws {
    let lab = try Lab(["archives"], real: true)
    let c = lab.config
    for name in ["Xcode.app", ".offload-1.app"] { try xcode(c.xcodeRoot + "/" + name) }
    try FileManager.default.createDirectory(atPath: c.xcodeRoot + "/Notes.app", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: c.xcodeRoot + "/Link.app", withDestinationPath: c.xcodeRoot + "/Xcode.app")
    func found(_ state: any MountStateReading = LiveState()) -> [String] {
        WrapperRunner(runner: EngineRunner()).managedXcodes(c, state: state)
    }
    #expect(found() == [c.xcodeRoot + "/Xcode.app"])
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "other", components: ["archives"]), config: c, fileManager: .default)
    #expect(found().isEmpty)

    let mounted = try Lab(real: true)
    try xcode(mounted.config.appMount + "/Xcode.app")
    let state = LiveState()
    func inImage() -> [String] { WrapperRunner(runner: EngineRunner()).managedXcodes(mounted.config, state: state) }
    #expect(inImage().isEmpty, "a folder without the image")
    let mount = try #require(Components.mounts(ids: ["xcode-apps"], config: mounted.config).first)
    state.attach(try #require(Components.mounts(ids: ["xcode-apps"], config: mounted.config.replacingRoot("/Volumes/Other")).first))
    #expect(inImage().isEmpty, "an image of another disk")
    state.detach(mount)
    state.attach(mount)
    #expect(inImage() == [mounted.config.appMount + "/Xcode.app"])
}

/// The Command Line Tools have no xcodebuild, so the answer is not to select them.
@Test(.enabled(if: hasTools)) func withTheDiskAwayAndTheToolsSelectedTheTextFits() throws {
    let lab = try Lab()
    guard case .refuse(let none, 69) = lab.plan(.xcodebuild, ["-list"], away: true) else { Issue.record("started"); return }
    #expect(none.contains("external disk") && none.contains("Connect the disk") && !none.contains(XcodesCompatibilityActions.recovery))
    #expect(none.contains("for example"))
    try xcode(lab.applications + "/Xcode-27.3.0-Beta.app")
    guard case .refuse(let one, 69) = lab.plan(.xcodebuild, ["-list"], away: true) else { return }
    #expect(one.contains("sudo xcode-select -s \(lab.applications)/Xcode-27.3.0-Beta.app") && !one.contains("for example"))
}

// MARK: - an Xcode on this Mac is found, not guessed

@Test func theXcodeOfThisMacIsNamed() throws {
    let folder = try engineTemporaryDirectory()
    func texts() -> [String] {
        [WrapperRunner.noSimctl(environment: [:], applications: folder), WrapperRunner.noSimctl(environment: ["DEVELOPER_DIR": tools], applications: folder)]
    }
    try FileManager.default.createDirectory(atPath: folder + "/Xcodes.app/Contents/MacOS", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: folder + "/Xcode.app", withDestinationPath: "/Volumes/gone/Xcode.app")
    for text in texts() { #expect(text.contains("for example") && text.contains("sudo xcode-select -s /Applications/Xcode.app"), "\(text)") }
    try xcode(folder + "/Xcode 27.app")
    for text in texts() { #expect(text.contains("sudo xcode-select -s '\(folder)/Xcode 27.app'") && !text.contains("for example"), "\(text)") }
}

@Test func theScriptWrapperFindsTheXcodeToo() throws {
    let folder = try engineTemporaryDirectory()
    func said() throws -> String {
        let check = ShimTemplates.loopCheck.replacingOccurrences(of: "/Applications/Xcode*", with: folder + "/Xcode*")
        let script = "#!/bin/zsh\nset -euo pipefail\nexport \(WrapperRunner.simctlVariable)=$$\n" + check
        let path = folder + "/check"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        let result = try SystemCommandRunner().run("/bin/zsh", arguments: ["-f", path], environment: [:])
        #expect(result.exitCode == 72, "\(result)")
        return result.stderr
    }
    #expect(try said().contains("for example: sudo xcode-select -s /Applications/Xcode.app"))
    try xcode(folder + "/Xcode 27.app")
    #expect(try said().contains("Select an Xcode: sudo xcode-select -s '\(folder)/Xcode 27.app'"))
}

@Test func aScriptWrapperFromTheLastBuildIsStillOurs() throws {
    let c = StorageConfig(root: "/Volumes/Old Disk", home: "/Users/someone")
    let current = ShimTemplates.simctl(toolPath: "/opt/homebrew/bin/macos-offload", config: c)
    let old = current.replacingOccurrences(of: ShimTemplates.loopCheck, with: """
      if [ "${MACOS_OFFLOAD_SIMCTL_PID:-}" = "$$" ]; then
        echo 'xcrun: error: unable to find utility "simctl", not a developer tool or in PATH' >&2
        echo 'Select an Xcode: sudo xcode-select -s /Applications/Xcode.app' >&2
        exit 72
      fi
      export MACOS_OFFLOAD_SIMCTL_PID=$$

    """)
    #expect(old != current)
    #expect(ShimTemplates.matchesInstalled(old, name: "simctl", config: c) && ShimTemplates.matchesInstalled(current, name: "simctl", config: c))
    #expect(!ShimTemplates.matchesInstalled(old + "\necho mine", name: "simctl", config: c))
}

// MARK: - a selection on the SSD

private func selecting(_ folder: String, _ more: @escaping EngineRunner.Handler = { _, _ in nil }) -> EngineRunner {
    EngineRunner { exe, args in exe == "/usr/bin/xcode-select" ? ProcessResult(exitCode: 0, stdout: folder + "\n", stderr: "") : more(exe, args) }
}

@Test func aSelectedXcodeOnTheSSDIsAWarningWithTheWayOff() throws {
    for ids in [["archives"], ["archives", "xcode-apps"]] {
        let c = try Lab(ids).config
        let app = (ids.count == 1 ? c.xcodeRoot : c.appMount) + "/Xcode.app"
        try xcode(app)
        let tool = XcodesCompatibilityActions(runner: selecting(app + "/Contents/Developer"), environment: [:])
        let check = try #require(tool.selectionWarning(c))
        #expect(check.status == .warn)
        for text in ["sudo xcode-select -s ", "git", "clang", app, "macos-offload xcodes run Xcode.app"] { #expect(check.humanLine.contains(text), "\(text)") }
        #expect(tool.doctor(config: c, requireXcodes: false, strict: false).checks.contains { $0.humanLine == check.humanLine })
        #expect(tool.doctor(config: c, requireXcodes: false, strict: true).checks.contains { $0.label == check.label && $0.status == .fail })
        // For a caller that only prints lines, such as an eject.
        #expect(tool.selectionNotice(c)?.contains("sudo xcode-select -s ") == true)
    }
    let c = try Lab().config
    for fine in [tools, "/Applications/Xcode.app/Contents/Developer"] where FileManager.default.fileExists(atPath: fine) {
        #expect(XcodesCompatibilityActions(runner: selecting(fine), environment: [:]).selectionNotice(c) == nil)
    }
}

// MARK: - last steps

@Test func anInstalledXcodeComesWithItsLastSteps() throws {
    let lab = try Lab(["archives"])
    let c = lab.config
    let bin = try engineTemporaryDirectory()
    for name in ["xcodes", "aria2c"] {
        try "#!/bin/sh\n".write(toFile: bin + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
    }
    let started = LockedBox<[String]>([])
    let app = c.xcodeRoot + "/Xcode-27.app"
    let tool = XcodesCompatibilityActions(runner: selecting(app + "/Contents/Developer"), environment: ["PATH": bin + ":/usr/bin"]) { exe, args, _ in
        started.update { $0.append(([exe] + args).joined(separator: " ")) }
        if args.first == "download" { try Data("x".utf8).write(to: URL(fileURLWithPath: args[3] + "/Xcode.xip")) }
        if args.first == "install" { try xcode(app) }
        return 0
    }
    let text = try tool.download("27.0", config: c, runtime: false, dryRun: false, cache: bin, freeBytes: { _ in .max }).joined(separator: "\n")
    #expect(!started.value.contains { $0.contains("runFirstLaunch") || $0.contains("runtime") }, "printed, not run")
    for step in ["Xcode-27.app --home \(c.home) -- xcodebuild -runFirstLaunch", "xcrun simctl runtime list", "xcrun simctl runtime delete"] {
        #expect(text.contains(step), "\(step)\n\(text)")
    }
    #expect(text.contains("sudo xcode-select -s ") && text.contains("git"))
    let mine = lab.applications + "/Xcode-26.app"
    try xcode(mine)
    let adopted = try tool.adopt(mine, config: c, dryRun: false).joined(separator: "\n")
    #expect(adopted.contains("Xcode-26.app --home \(c.home) -- xcodebuild -runFirstLaunch") && adopted.contains("sudo xcode-select -s "))
}

@Test func aRuntimeComesWithApplesCommandsForTheInternalOne() throws {
    let lab = try Lab(["archives"])
    let c = lab.config
    let source = c.home + "/New.dmg"
    try "new".write(toFile: source, atomically: true, encoding: .utf8)
    var tool = XcodesCompatibilityActions(runner: EngineRunner(), environment: ["PATH": "/usr/bin"]) { _, args, _ in
        try Data().write(to: URL(fileURLWithPath: args[3] + "/iOS.dmg"))
        return 0
    }
    tool.places = try placesWithAnXcode()
    let imported = try tool.importRuntime(source, config: c, dryRun: false)
    let downloaded = try tool.download("iOS 26.0", config: c, runtime: true, dryRun: false, cache: c.home, freeBytes: { _ in .max })
    for lines in [imported, downloaded] {
        let text = lines.joined(separator: "\n")
        #expect(text.contains("xcrun simctl runtime list") && text.contains("xcrun simctl runtime delete ") && text.contains("xcodebuild -importPlatform"), "\(text)")
    }
}

// MARK: - XCODES_DIRECTORY at login

@Test func aLoginValueOnTheSSDIsClearedWhenTheDiskGoes() throws {
    let lab = try Lab(["archives"])
    let c = lab.config
    let login = LockedBox("")
    let runner = EngineRunner { exe, args in
        guard exe == "/bin/launchctl" else { return nil }
        if args.first == "getenv" { return ProcessResult(exitCode: 0, stdout: login.value, stderr: "") }
        if args.first == "setenv" { login.update { $0 = args.last ?? "" } }
        if args.first == "unsetenv" { login.update { $0 = "" } }
        return nil
    }
    let tool = XcodesCompatibilityActions(runner: runner, environment: [:])
    try FileManager.default.createDirectory(atPath: c.xcodeRoot, withIntermediateDirectories: true)
    _ = try tool.installEnvironment(directory: c.xcodeRoot, config: c, dryRun: true)
    #expect(login.value.isEmpty)
    let lines = try tool.installEnvironment(directory: c.xcodeRoot, config: c, dryRun: false)
    #expect(login.value == c.xcodeRoot && lines.contains("export XCODES_DIRECTORY=\(c.xcodeRoot.shellQuoted)"))
    try FileManager.default.moveItem(atPath: c.root, toPath: c.root + ".away")
    try XcodesSettings(config: c, runner: runner).refresh()
    #expect(login.value.isEmpty)
    // The folder of the disk is not there now.
    for folder in [c.xcodeRoot, c.home + "/none"] {
        #expect(throws: CommandError.self) { try tool.installEnvironment(directory: folder, config: c, dryRun: false) }
    }
    #expect(login.value.isEmpty)
    // A folder on this Mac is as good as before.
    let mine = c.home + "/Xcodes"
    try FileManager.default.createDirectory(atPath: mine, withIntermediateDirectories: true)
    _ = try tool.installEnvironment(directory: mine, config: c, dryRun: false)
    #expect(login.value == mine)
}

@Test func aFolderOnAnotherDiskIsRefusedForTheLoginValue() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let runner = EngineRunner()
    let tool = XcodesCompatibilityActions(runner: runner, environment: [:])
    // The same disk as a folder that nothing manages: no agent would clear the value.
    try FileManager.default.createDirectory(atPath: c.xcodeRoot, withIntermediateDirectories: true)
    let error = #expect(throws: CommandError.self) { try tool.installEnvironment(directory: c.xcodeRoot, config: c, dryRun: false) }
    #expect(error?.message.contains("macos-offload xcodes install-profile") == true)
    // /dev is another file system than the home on every Mac.
    #expect(throws: CommandError.self) { try tool.installEnvironment(directory: "/dev", config: c, dryRun: false) }
    #expect(!runner.commands.contains { $0.contains("setenv") })
}

// MARK: - simctl errors

@Test(arguments: ["An error was encountered (domain=NSPOSIXErrorDomain, code=1):\nError Domain=NSCocoaErrorDomain Code=513 \"no permission\"",
                  "Unable to boot device because it is stuck in creation state."])
func aPrivacyErrorOfTheSimulatorsSaysWhatToDo(_ text: String) throws {
    let runner = EngineRunner { exe, _ in exe == "/usr/bin/xcrun" ? ProcessResult(exitCode: 1, stdout: "", stderr: text + "\n") : nil }
    let error = #expect(throws: CommandError.self) { try SimulatorActions(runner: runner).listDevices(availableOnly: true) }
    let lines = (error?.message ?? "").components(separatedBy: text + "\n")
    #expect(lines.count == 2 && lines.last?.contains("Privacy & Security") == true && lines.last?.contains("\n") == false, "\(lines)")
    let other = EngineRunner { _, _ in ProcessResult(exitCode: 1, stdout: "", stderr: "Invalid device: Code=5130") }
    let plain = #expect(throws: CommandError.self) { try SimulatorActions(runner: other).listDevices(availableOnly: true) }
    #expect(plain?.message == "Invalid device: Code=5130")
}
