import Foundation
import Testing
@testable import MacOSOffloadCore

private func fill(_ path: String, megabytes: Int = 60) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try Data(repeating: 7, count: megabytes * 1_000_000).write(to: URL(fileURLWithPath: path + "/file"))
}

/// Setup in a fake world: what it says and asks, with an answer for the start of a question.
private final class Conversation {
    let world: ComponentWorld
    var answers: [String: String]
    var said: [String] = []
    var asked: [String] = []
    var applications: String
    var options = Setup.Options(toolPath: "/tmp/macos-offload")

    init(_ world: ComponentWorld, _ answers: [String: String] = [:]) throws {
        self.world = world
        self.answers = answers
        applications = try engineTemporaryDirectory()
        options.load = false
        options.shell = false
        options.cleanCaches = false
    }

    func run() throws {
        said = []
        asked = []
        var setup = Setup(runner: world.runner, ask: { question in
            self.asked.append(question)
            return self.answers.first { question.hasPrefix($0.key) }?.value ?? ""
        }, say: { self.said.append($0) })
        // Enough to pass the check, too little for the real reserve file.
        setup.actions = MountActions(runner: world.runner, state: world.state, reserve: SpaceReserve(freeBytes: { _ in 3_900_000_000 }),
                                     probe: StaticMountProbe(dead: []))
        setup.applications = applications
        try setup.run(config: world.config, options: options)
    }

    func stopped() -> CommandError? { #expect(throws: CommandError.self) { try run() } }
    func said(_ text: String) -> Bool { said.contains { $0.contains(text) } }
    func asked(_ start: String) -> Bool { asked.contains { $0.hasPrefix(start) } }
}

// MARK: - staying on this Mac

@Test func setupAsksWhatStaysOnTheMacAndRemembersIt() throws {
    let world = try ComponentWorld()
    let talk = try Conversation(world, ["Keep any": "archives, previews"])
    try talk.run()
    #expect(talk.said("(archives)"), "the names to type are shown")
    #expect(world.saved()?.pinned == ["archives", "previews"])
    #expect(!world.attached.contains("archives") && world.attached.contains("devices"))
    #expect(talk.said.suffix(2).first?.hasPrefix("This Mac now has ") == true && talk.said.last?.hasPrefix("Ready.") == true)

    // The next run neither offers them nor asks again.
    try talk.run()
    #expect(!talk.asked("Keep any") && !talk.asked("Add everything"))
    #expect(talk.said("Kept on this Mac, as you chose: archives, previews"))
    #expect(!world.attached.contains("archives"))

    // Naming one brings it back.
    talk.options.add = ["archives"]
    try talk.run()
    #expect(world.attached.contains("archives"))
    #expect(world.saved()?.pinned == ["previews"])
}

@Test func setupExceptNeedsNoQuestion() throws {
    let world = try ComponentWorld()
    let talk = try Conversation(world)
    talk.options.yes = true
    talk.options.except = ["archives"]
    try talk.run()
    #expect(talk.asked.isEmpty)
    #expect(world.saved()?.pinned == ["archives"] && !world.attached.contains("archives"))

    talk.options.except = ["devices"]
    #expect(talk.stopped()?.message.contains("mounts restore --only devices") == true)
    talk.options.except = ["nonsense"]
    #expect(talk.stopped()?.message.contains("nonsense") == true)
    talk.options.except = ["rustup"]
    talk.options.add = ["rustup"]
    #expect(talk.stopped()?.exitCode == 64)
}

@Test func aLaterSetupAsksWhatStaysBeforeItAddsTheRest() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data"]))
    let talk = try Conversation(world, ["Keep any": "devices", "Add everything": "y"])
    try talk.run()
    #expect(world.saved()?.pinned == ["devices"])
    #expect(world.attached == ["derived-data", "archives", "device-support", "device-support-watchos", "device-support-tvos", "device-support-visionos", "device-support-macos", "previews", "test-devices"])
}

@Test func aNameThatIsNotInTheListIsAskedForAgain() throws {
    let world = try ComponentWorld()
    let talk = try Conversation(world, ["Keep any": "archive"])
    #expect(talk.stopped()?.message.contains("Nothing was changed") == true)
    #expect(talk.asked.filter { $0.hasPrefix("Keep any") }.count == 3)
    #expect(talk.said("Not in the list: archive"))
    #expect(world.saved() == nil)
    talk.answers = ["Keep any": "no"]
    try talk.run()
    #expect(world.saved()?.pinned == nil)
}

// MARK: - optional tools

@Test func setupAsksOnceForSeveralOptionalTools() throws {
    let world = try ComponentWorld()
    let home = world.config.home
    try fill(home + "/.rustup")
    try fill(home + "/Library/Caches/JetBrains", megabytes: 70)
    let talk = try Conversation(world, ["Start?": "n"])
    for (answer, count) in [("", 1), ("none", 1), ("2", 1), ("7", 3), ("x", 3)] {
        talk.answers["Which"] = answer
        _ = talk.stopped()
        #expect(talk.asked.filter { $0.hasPrefix("Which") }.count == count, "\(answer)")
        #expect(!talk.asked("Also move"))
    }
    #expect(talk.said("1. Rust toolchains (rustup)") && talk.said("2. JetBrains"))
    #expect(talk.said("stop working while the SSD is unplugged"))
}

@Test func theChosenNumbersAreInstalled() throws {
    for (answer, expected) in [("2", ["jetbrains"]), ("1 2", ["rustup", "jetbrains"]), ("all", ["rustup", "jetbrains"]), ("rustup", ["rustup"])] {
        let world = try ComponentWorld()
        // Only counted by setup. The fake image world cannot copy, so nothing else is there.
        let talk = try Conversation(world, ["Which": answer])
        let extras = ["rustup", "jetbrains"].compactMap { id in
            Components.component(id).map { Setup.Usage(id: id, title: $0.title, bytes: 60_000_000, moves: true) }
        }
        let setup = Setup(runner: world.runner, ask: { _ in answer }, say: { talk.said.append($0) })
        #expect(try setup.chooseOptional(extras) == expected, "\(answer)")
    }
}

@Test func aFolderThatIsTheUsersOwnLinkIsLeftAlone() throws {
    let world = try ComponentWorld()
    let elsewhere = try engineTemporaryDirectory()
    try fill(elsewhere)
    let developer = world.config.home + "/Library/Developer/Xcode"
    try FileManager.default.createDirectory(atPath: developer, withIntermediateDirectories: true)
    for path in [world.config.home + "/.rustup", developer + "/Archives"] {
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
    }
    let talk = try Conversation(world)
    try talk.run()
    #expect(talk.said.contains("Rust toolchains: your own link, left as it is"))
    #expect(talk.said.contains("Xcode Archives: your own link, left as it is"))
    #expect(!world.attached.contains("archives") && world.attached.contains("devices"))
    #expect(world.saved()?.pinned == nil, "a link is not a choice for later")
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: developer + "/Archives") == elsewhere)
    talk.options.add = ["rustup"]
    #expect(talk.stopped()?.message.contains("your own link") == true)
}

/// The simulator folders are looked at before every move, also when they do not move.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aLinkedSimulatorFolderDoesNotStopTheOtherMoves() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: QuietRunner())
    let ids = ["archives", "previews"]
    defer {
        for mount in Components.mounts(ids: ids, config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    let elsewhere = try engineTemporaryDirectory()
    let sets = Components.mounts(ids: ["devices", "test-devices"], config: config)
    for set in sets {
        try FileManager.default.createDirectory(atPath: (set.mountPoint as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: set.mountPoint, withDestinationPath: elsewhere)
    }
    let file = config.mountArchivesMount + "/A.xcarchive"
    try fill(file)
    func install(_ request: ComponentRequest, dryRun: Bool = false) throws {
        _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: dryRun, components: request, localData: .migrate)
    }
    for dryRun in [true, false] { try install(ComponentRequest(only: ids), dryRun: dryRun) }
    #expect(try actions.state.mounts().entry(at: config.mountArchivesMount) != nil)
    for dryRun in [true, false] { _ = try actions.restore(config: config, only: ["archives"], dryRun: dryRun) }
    #expect(FileManager.default.fileExists(atPath: file) || (try? StorageTransfer.entries(file)) != nil)
    // The named one is still refused.
    for set in sets {
        let error = #expect(throws: CommandError.self) { try install(ComponentRequest(only: [set.id])) }
        #expect(error?.message.contains("link") == true, "\(error?.message ?? "")")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: set.mountPoint) == elsewhere)
    }
}

@Test func aLinkedSimulatorFolderIsOnlyLookedAt() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", "runtimes"]))
    let elsewhere = try engineTemporaryDirectory()
    let set = try #require(Components.mounts(ids: ["test-devices"], config: world.config).first)
    try FileManager.default.createDirectory(atPath: (set.mountPoint as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: set.mountPoint, withDestinationPath: elsewhere)
    for dryRun in [true, false] {
        _ = try world.actions.restore(config: world.config, only: ["archives"], dryRun: dryRun, freeBytes: { _ in .max })
    }
    #expect(world.attached == ["runtimes"])
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["runtimes"]), config: world.config, dryRun: false)
    #expect(world.attached == ["archives"])
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: set.mountPoint) == elsewhere)
}

// MARK: - Xcode, OrbStack and Docker

@Test func setupNamesTheStepsForAnXcodeOnTheMac() throws {
    let world = try ComponentWorld()
    let talk = try Conversation(world, ["Start?": "n"])
    let app = talk.applications + "/Xcode.app"
    try fill(app + "/Contents/Developer")
    try fill(talk.applications + "/Xcodes.app/Contents/MacOS")
    _ = talk.stopped()
    #expect(talk.said("Xcode.app uses 60 MB"))
    #expect(!talk.said("Xcodes.app"))
    let steps = talk.said.filter { $0.hasPrefix("  1. ") || $0.hasPrefix("  2. ") || $0.hasPrefix("  3. ") || $0.hasPrefix("  4. ") }
    try #require(steps.count == 4, "\(steps)")
    #expect(steps[0].contains("sudo xcode-select --switch /Library/Developer/CommandLineTools"))
    #expect(steps[1].contains("macos-offload xcodes adopt " + app.shellQuoted))
    #expect(steps[2].contains("Trash"))
    #expect(steps[3].contains(world.config.xcodeRoot) && steps[3].contains("macos-offload xcodes run Xcode.app -- xcodebuild -version"))

    // The printed command is accepted by the tool.
    let tool = XcodesCompatibilityActions(runner: world.runner)
    let plan = try tool.adopt(app, config: world.config, dryRun: true)
    #expect(plan.first == "Copy \(app) to \(world.config.xcodeRoot)/Xcode.app")
}

@Test func theStepsForOrbStackAndDockerEndInACheckedInstall() throws {
    let world = try ComponentWorld()
    let (root, home) = (world.config.root, world.config.home)
    try fill(home + "/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data", megabytes: 101)
    try fill(home + "/Library/Containers/com.docker.docker/Data/vms", megabytes: 101)
    let talk = try Conversation(world, ["Start?": "n"])
    _ = talk.stopped()
    let settings = [("orbstack", "OrbStack", "/.orbstack/vmconfig.json", "data_dir", "data.img.raw"),
                    ("docker", "Docker", "/Library/Group Containers/group.com.docker/settings-store.json", "diskImageLocation", "Docker.raw")]
    for (id, folder, file, key, image) in settings {
        let place = root + "/" + folder
        #expect(talk.said("macos-offload mounts install --profile yolo --only \(id)"))
        #expect(talk.said("choose \(place)"))
        #expect(talk.said("macos-offload tools adopt \(id) \(place.shellQuoted)"))

        _ = try world.install(ComponentRequest(profile: .yolo, only: [id]))
        // What the product does in the second step.
        try fill(place, megabytes: 1)
        try FileManager.default.moveItem(atPath: place + "/file", toPath: place + "/" + image)
        try FileManager.default.createDirectory(atPath: ((home + file) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try #"{"\#(key)":"\#(place)"}"#.write(toFile: home + file, atomically: true, encoding: .utf8)
        #expect(world.actions.toolChecks(world.config).first { $0.label == id + " storage" }?.status == .warn)
        _ = try world.actions.transferTool(id, action: "adopt", path: place, config: world.config, dryRun: false)
        #expect(world.actions.toolChecks(world.config).first { $0.label == id + " storage" }?.status == .pass)
    }
}

// MARK: - what cannot be made again

@Test func setupSaysThatArchivesAndSimulatorsNeedAnotherBackup() throws {
    let world = try ComponentWorld()
    let talk = try Conversation(world, ["Start?": "n"])
    _ = talk.stopped()
    let line = try #require(talk.said.first { $0.contains("cannot be made again") })
    #expect(line.hasPrefix("Archives and simulator data ") && line.contains("backup") && line.contains("SSD"))
    talk.answers["Keep any"] = "archives,devices,test-devices"
    _ = talk.stopped()
    #expect(!talk.said("cannot be made again"))
    talk.answers["Keep any"] = "devices,test-devices"
    _ = talk.stopped()
    #expect(talk.said.contains { $0.hasPrefix("Archives cannot be made again") })
}

/// GitHub's Macs have many Xcodes, and counting all their files took setup more than ten minutes.
@Test func setupStopsMeasuringXcodesInTime() throws {
    var setup = Setup(runner: EngineRunner(), ask: { _ in nil }, say: { _ in })
    setup.applications = try engineTemporaryDirectory()
    for name in ["Xcode-1.app", "Xcode-2.app"] { try fill(setup.applications + "/" + name + "/Contents/Developer") }
    let config = StorageConfig(root: "/Volumes/SSD", home: try engineTemporaryDirectory())
    #expect(setup.xcodeAdvice(config: config).filter { $0.contains(".app uses ") }.count == 2)
    setup.measuringTime = .zero
    let late = setup.xcodeAdvice(config: config).joined(separator: "\n")
    #expect(late.contains("Xcode-1.app is in ") && late.contains("Xcode-2.app is in ") && !late.contains(" uses "), "\(late)")
}
