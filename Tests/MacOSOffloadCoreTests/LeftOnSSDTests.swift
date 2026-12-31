import Foundation
import Testing
@testable import MacOSOffloadCore

private func put(_ path: String, _ text: String = "x") throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

private extension ComponentWorld {
    func image(_ id: String) throws -> String { try #require(Components.mounts(ids: [id], config: config).first).imagePath }

    func remove(_ ids: [String], dryRun: Bool = false) throws -> [String] {
        ActionLogFormatter.messages(for: try actions.uninstall(components: ComponentRequest(only: ids), config: config, dryRun: dryRun))
    }

    func restore(_ only: [String]? = nil, leave: Bool = false, dryRun: Bool = false) throws -> [String] {
        try actions.restore(config: config, only: only, leaveOnSSD: leave, dryRun: dryRun, freeBytes: { _ in .max })
    }

    /// Runs a printed `mounts install` command.
    func runInstall(_ command: String) throws {
        let words = command.split(separator: " ").map(String.init)
        func value(_ option: String) -> String? { words.firstIndex(of: option).map { words[$0 + 1] } }
        try #require(words.prefix(3) == ["macos-offload", "mounts", "install"], "\(command)")
        let policy: LocalDataPolicy = words.contains("--migrate") ? .migrate : words.contains("--backup-only") ? .backupOnly : .requireChoice
        _ = try install(ComponentRequest.parse(profile: value("--profile"), only: value("--only"), except: nil), localData: policy)
    }

    /// What setup prints on a run that changes nothing.
    func setup(_ change: (inout Setup.Options) -> Void = { $0.dryRun = true }, answer: @escaping (String) -> String? = { _ in "" }) throws -> [String] {
        let said = LockedBox([String]())
        var setup = Setup(runner: runner, ask: { question in
            said.update { $0.append("ASK " + question) }
            return answer(question)
        }, say: { line in said.update { $0.append(line) } })
        setup.actions = MountActions(runner: runner, state: state, reserve: SpaceReserve(freeBytes: { _ in 3_900_000_000 }), probe: StaticMountProbe(dead: []))
        setup.applications = try engineTemporaryDirectory()
        var options = Setup.Options(toolPath: "/tmp/macos-offload")
        (options.load, options.shell, options.cleanCaches) = (false, false, false)
        change(&options)
        do { try setup.run(config: config, options: options) } catch let error as CommandError where error.message.hasPrefix("Stopped.") {}
        return said.value.flatMap { $0.split(separator: "\n").map(String.init) }
    }
}

/// The commands in some lines, by the text in front of them.
private func commands(_ lines: [String], after start: String) -> [String] {
    lines.flatMap { $0.split(separator: "\n") }.compactMap { line in
        guard line.trimmingCharacters(in: .whitespaces).hasPrefix(start), let range = line.range(of: "macos-offload mounts install") else { return nil }
        return String(line[range.lowerBound...].prefix { $0 != "," })
    }
}

// MARK: - uninstall --only

@Test func uninstallOfOneComponentSaysWhereItsFilesAreAndHowTheyComeBack() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "pip", "go"]))
    let image = try world.image("archives")
    try put(image + "/bands/0")
    let pip = world.config.root + "/Tools/pip.noindex"
    try put(pip + "/file")
    for dryRun in [true, false] {
        let lines = try world.remove(["archives", "pip", "go"], dryRun: dryRun)
        let archives = try #require(lines.first { $0.hasPrefix("Turn off archives") })
        #expect(archives.contains(image) && archives.contains("folder on this Mac is empty"))
        #expect(archives.contains("macos-offload mounts restore --only archives"))
        #expect(lines.contains { $0.hasPrefix("Turn off pip") && $0.contains(pip) && !$0.contains("mounts restore") })
        #expect(lines.contains { $0 == "Turn off go. It has no files on the SSD." })
        #expect(commands(lines, after: "To use them again").count == 2)
        if dryRun { #expect(world.attached == ["archives", "previews"]) }
        guard !dryRun else { continue }
        // Restore alone cannot: the component is not installed any more.
        #expect(throws: CommandError.self) { try world.restore(["archives"]) }
        for command in commands(lines, after: "To use them again") { try world.runInstall(command) }
        #expect(world.attached == ["archives", "previews"])
        #expect(try ToolStorage.all.first { $0.id == "pip" }?.directory(world.config, world.saved()) == pip)
        _ = try world.restore(["archives"])
        #expect(world.attached == ["previews"])
    }
}

/// The part that was switched off earlier has new files on this Mac. It must not block the others.
@Test func theCommandAfterAFullUninstallWorksWithNewLocalFiles() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "pip"]))
    for id in ["archives", "previews"] { try put(try world.image(id) + "/bands/0") }
    try put(world.config.root + "/Tools/pip.noindex/file")
    func command(_ lines: [String]) throws -> String {
        let line = try #require(lines.first { $0.hasPrefix("To use them again: ") })
        return String(line.dropFirst("To use them again: ".count))
    }
    #expect(try !command(world.actions.leftAfterUninstall(config: world.config)).contains("--backup-only"))
    _ = try world.remove(["archives"])
    try put(world.config.mountArchivesMount + "/New.xcarchive", "new")

    let lines = world.actions.leftAfterUninstall(config: world.config)
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    #expect(world.saved() == nil)
    try world.runInstall(command(lines))
    #expect(world.attached == ["archives", "previews"] && world.saved()?.components?.contains("pip") == true)
    #expect(lines.contains { $0.contains("archives") && $0.contains("UserBackups") && $0.contains("this Mac") }, "\(lines)")
    let backups = try FileManager.default.subpathsOfDirectory(atPath: world.config.mountUserBackupRoot)
    #expect(backups.contains { $0.hasSuffix("/archives/New.xcarchive") }, "\(backups)")
}

@Test func anAdoptedFolderIsNamedWithTheStepThatUsesItAgain() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "gradle"]))
    let folder = world.config.root + "/MyGradle"
    try put(folder + "/file")
    _ = try world.actions.transferTool("gradle", action: "adopt", path: folder, config: world.config, dryRun: false)
    let line = try #require(try world.remove(["gradle"]).first { $0.hasPrefix("Turn off gradle") })
    #expect(line.contains(folder) && line.contains("macos-offload tools adopt gradle \(folder)"))
    try world.runInstall(try #require(commands([line], after: "To use them again").first))
    _ = try world.actions.transferTool("gradle", action: "adopt", path: folder, config: world.config, dryRun: false)
    #expect(world.saved()?.toolDirectories?["gradle"] == "MyGradle")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func thePrintedStepsBringTheFilesBackWithARealImage() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: QuietRunner())
    defer {
        for mount in Components.mounts(ids: ["archives", "previews"], config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    let file = config.mountArchivesMount + "/A.xcarchive"
    try put(file, "mine")
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: ["archives", "previews"]), localData: .migrate)
    let plan = try actions.uninstall(components: ComponentRequest(only: ["archives"]), config: config, dryRun: true)
    #expect(commands(plan, after: "To use them again") == ["macos-offload mounts install --only archives"])
    let lines = try actions.uninstall(components: ComponentRequest(only: ["archives"]), config: config, dryRun: false)
    #expect(lines.contains { $0.contains("Turn off archives. Its files stay") && $0.contains("folder on this Mac is empty") }, "\(lines)")
    #expect(!FileManager.default.fileExists(atPath: file))
    #expect(commands(lines, after: "To use them again") == ["macos-offload mounts install --only archives"])
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: ["archives"]))
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "mine")
    _ = try actions.restore(config: config, only: ["archives"], dryRun: false)
    #expect(try actions.state.mounts().entry(at: config.mountArchivesMount) == nil)
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "mine")
}

// MARK: - setup and install

@Test func setupTellsKeptFromSwitchedOff() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "device-support"]))
    for id in ["archives", "previews"] { try put(try world.image(id) + "/bands/0") }
    _ = try world.remove(["archives"])
    _ = try world.restore(["previews"])
    _ = try world.install(ComponentRequest(except: ["devices"]))

    let image = try world.image("archives")
    let profile = try world.install(ComponentRequest(profile: .standard), dryRun: true).flatMap { $0.split(separator: "\n").map(String.init) }
    for lines in [try world.setup(), profile] {
        let kept = try #require(lines.first { $0.hasPrefix("Kept on this Mac") })
        #expect(kept.contains("devices, previews") && !kept.contains("archives"), "\(kept)")
        #expect(lines.contains { $0.hasPrefix("Off, its files are still on the SSD at \(image): archives") }, "\(lines)")
        // The copy that a restore leaves behind is not the only one.
        #expect(!lines.contains { $0.hasPrefix("Off") && $0.contains("previews") })
        #expect(commands(lines, after: "To use them again") == ["macos-offload mounts install --only archives"])
    }
    // Files that came to the Mac meanwhile do not break the command.
    try put(world.config.mountArchivesMount + "/New.xcarchive")
    let command = try #require(commands(try world.setup(), after: "To use them again").first)
    #expect(command.hasSuffix("--backup-only"))
    let policy = try ComponentRequest.parse(profile: nil, only: "archives", except: nil)
    #expect(world.actions.installPlan(config: world.config, request: policy, policy: .backupOnly).lines.contains { $0.contains("backup on the SSD") })
    try FileManager.default.removeItem(atPath: world.config.mountArchivesMount + "/New.xcarchive")
    try world.runInstall("macos-offload mounts install --only archives")
    #expect(try !world.setup().contains { $0.hasPrefix("Off") })
    #expect(world.saved()?.leftOnSSD == nil)
}

@Test func aSwitchedOffComponentWithTheDiskAwayIsNotCalledKept() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    try put(try world.image("archives") + "/bands/0")
    world.detachAll()
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".away")
    let lines = try world.remove(["archives"])
    #expect(lines.contains { $0.hasPrefix("Turn off archives. Its files stay on the SSD") }, "\(lines)")
    try world.plugIn()
    #expect(try world.setup().contains { $0.hasPrefix("Off, its files") && $0.contains("archives") })
}

@Test func everyPrintedCommandForAKeptComponentWorks() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data"]))
    let ids = ["archives", "pnpm", "docker", "xcode-apps", "runtimes", "rustup"]
    _ = try world.install(ComponentRequest(except: ids))
    let lines = try world.setup()
    let printed = commands(lines, after: "To move ")
    #expect(printed.count == ids.count, "\(lines)")
    #expect(!lines.contains { $0.contains("--add NAME") })
    for command in printed { try world.runInstall(command) }
    #expect(Set(world.saved()?.components ?? []) == Set(ids + ["derived-data"]))
}

@Test func aKeptFolderWithFilesIsMovedByThePrintedCommand() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data"]))
    _ = try world.install(ComponentRequest(except: ["archives"]))
    try put(world.config.mountArchivesMount + "/A.xcarchive")
    #expect(commands(try world.setup(), after: "To move archives") == ["macos-offload mounts install --only archives --migrate"])
}

/// The image still has the files as they were at the restore. A changed or deleted local file
/// makes a plain --migrate stop.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"), arguments: ["same", "changed", "deleted"])
func aRestoredFolderGoesBackToTheSSDWithThePrintedCommand(_ change: String) throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: QuietRunner())
    defer {
        for mount in Components.mounts(ids: ["archives", "previews"], config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    func install(_ request: ComponentRequest, _ policy: LocalDataPolicy) throws {
        _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false, components: request, localData: policy)
    }
    let (a, b) = (config.mountArchivesMount + "/A.xcarchive", config.mountArchivesMount + "/B.xcarchive")
    try put(a, "a")
    try put(b, "b")
    try install(ComponentRequest(only: ["archives", "previews"]), .migrate)
    _ = try actions.restore(config: config, only: ["archives"], dryRun: false)
    if change == "changed" { try put(a, "newer") }
    if change == "deleted" { try FileManager.default.removeItem(atPath: a) }
    if change != "same" { #expect(throws: CommandError.self) { try install(ComponentRequest(only: ["archives"]), .migrate) } }

    let notes = actions.pinnedNotes(["archives"], config: config, saved: try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default))
        .flatMap { $0.split(separator: "\n").map(String.init) }
    let line = try #require(notes.first { $0.contains("To move archives") })
    let move = try #require(line.range(of: "mv ").map { String(line[$0.lowerBound...]) }?.components(separatedBy: " && ").first)
    #expect(try SystemCommandRunner().run("/bin/sh", arguments: ["-c", move], environment: [:]).succeeded, "\(move)")
    #expect(commands(notes, after: "To move archives") == ["macos-offload mounts install --only archives --migrate"])
    try install(ComponentRequest(only: ["archives"]), .migrate)
    #expect(try actions.state.mounts().entry(at: config.mountArchivesMount) != nil)
    #expect((try? String(contentsOfFile: a, encoding: .utf8)) == ["same": "a", "changed": "newer"][change])
    #expect(try String(contentsOfFile: b, encoding: .utf8) == "b")
    // Nothing is deleted: the old copy has a name of its own, which the note gives.
    let old = try #require(Components.mounts(ids: ["archives"], config: config).first).imagePath.replacingOccurrences(of: ".sparsebundle", with: "-old.sparsebundle")
    #expect(FileManager.default.fileExists(atPath: old) && notes.contains { $0.contains(old) && $0.contains("Delete it") })
}

/// Both sources of runtimes cannot be installed together.
@Test(arguments: [["archives", "runtimes"], ["runtimes"]])
func theWayBackToRuntimesTakesTheOtherSourceOutFirst(_ installed: [String]) throws {
    let world = try ComponentWorld()
    let all = Array(Set(installed + ["archives"]))
    _ = try world.install(ComponentRequest(profile: .yolo, only: all))
    let image = try world.image("runtimes")
    try put(image + "/bands/0")
    // The mounts in memory are not read-only, so the test swaps the two names around the image.
    let saved = try #require(world.saved())
    let table = installed.count == 1 ? ["runtime-image"] : ["archives", "runtime-image"]
    let now = saved.with(components: table, profile: nil)
    try MountLifecycleFiles.write(configuration: now, config: world.config, fileManager: .default)
    world.state.detach(try #require(Components.mounts(ids: ["runtimes"], config: world.config).first))
    if installed.count == 1 { world.state.detach(try #require(Components.mounts(ids: ["archives"], config: world.config).first)) }
    for record in [now, now.with(leftOnSSD: ["runtimes": String(image.dropFirst(world.config.root.count + 1))])] {
        try MountLifecycleFiles.write(configuration: record, config: world.config, fileManager: .default)
        world.state.attach(try #require(Components.mounts(ids: ["runtime-image"], config: world.config).first))
        let notes = world.actions.pinnedNotes(["runtimes"], config: world.config, saved: record).flatMap { $0.split(separator: "\n").map(String.init) }
        let line = try #require(notes.first { $0.contains("To move runtimes") || $0.contains("To use them again") }, "\(notes)")
        let command = String(line[try #require(line.range(of: "macos-offload mounts install --profile")).lowerBound...].prefix { $0 != "," })
        #expect(throws: CommandError.self) { try world.runInstall(command) }
        // --only does not remove the only component, so a folder without an image goes in first.
        #expect(line.contains("macos-offload mounts install --only runtime-installers") == (installed.count == 1), "\(line)")
        if installed.count == 1 {
            #expect(commands([line], after: "To ").first?.contains("--only runtime-installers") == true)
            // The mount in memory is not read-only either, so the record stands in for that install.
            try MountLifecycleFiles.write(configuration: record.with(components: table + ["runtime-installers"], profile: nil), config: world.config, fileManager: .default)
        }
        #expect(line.contains("macos-offload mounts uninstall --only runtime-image"), "\(line)")
        _ = try world.remove(["runtime-image"])
        try world.runInstall(command)
        #expect(world.attached.contains("runtimes") && world.saved()?.components?.contains("runtimes") == true)
        try FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: true)
        world.state.detach(try #require(Components.mounts(ids: ["runtimes"], config: world.config).first))
    }
}

@Test func aLinkedToolFolderIsNamedBeforeTheCommandThatNeedsIt() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "pip", "gradle"]))
    let elsewhere = try engineTemporaryDirectory()
    let stores = [world.config.root + "/Tools/pip.noindex", world.config.root + "/Tools/gradle"]
    for store in stores {
        try FileManager.default.removeItem(atPath: store)
        try FileManager.default.createSymbolicLink(atPath: store, withDestinationPath: elsewhere)
    }
    _ = try world.restore(["pip", "gradle"])
    let lines = try world.setup()
    for (id, store) in zip(["pip", "gradle"], stores) {
        let line = try #require(lines.first { $0.contains("To move \(id)") })
        #expect(line.contains(store) && line.contains("link"), "\(line)")
        let command = try #require(commands([line], after: "To move ").first)
        #expect(throws: CommandError.self) { try world.runInstall(command) }
        try FileManager.default.removeItem(atPath: store)
        try world.runInstall(command)
    }
    #expect(Set(world.saved()?.components ?? []) == ["archives", "pip", "gradle"])
}

@Test func thePlanSaysWhichFilesAreAlreadyOnTheSSD() throws {
    let world = try ComponentWorld()
    let request = ComponentRequest(profile: .yolo, only: ["archives", "previews", "colima", "npm", "go", "runtime-installers"])
    // The world makes an empty file or folder for every image, this one in the folder of the installers.
    try FileManager.default.removeItem(atPath: world.config.runtimeInstallers)
    func lines() -> [String] { world.actions.installPlan(config: world.config, request: request, policy: .requireChoice).lines }
    #expect(lines().contains { $0.contains("Start empty on the SSD: archives, previews, colima, runtime-installers, go, npm") || $0.contains("Start empty on the SSD: ") })
    #expect(!lines().contains { $0.contains("already on the SSD") })
    for id in ["archives", "colima"] { try put(try world.image(id) + "/bands/0") }
    try put(world.config.root + "/Tools/go.noindex/build/file")
    try put(world.config.runtimeInstallers + "/iOS.dmg")
    let used = try #require(lines().first { $0.contains("Use the files that are already on the SSD: ") })
    for id in ["archives", "colima", "go", "runtime-installers"] { #expect(used.contains(id)) }
    let empty = try #require(lines().first { $0.contains("Start empty on the SSD: ") })
    #expect(empty.hasSuffix(": previews, npm"), "\(empty)")
}

// MARK: - restore

@Test func aRefusedRestoreNamesAStepThatWorksForEachComponent() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["docker", "orbstack", "colima", "android-avd", "npm", "archives"]))
    for id in ["docker", "orbstack", "npm"] { try put(world.config.root + "/Tools/\(id)/file") }
    let error = try #require(#expect(throws: CommandError.self) { try world.restore() })
    #expect(!error.message.contains("tools export") && !error.message.contains("colima") && !error.message.contains("android-avd"))
    #expect(error.message.contains("Move them back in Docker Desktop first") && error.message.contains("Move them back in OrbStack first"))
    #expect(error.message.contains("--leave-on-ssd"))

    let plan = try world.restore(dryRun: true)
    let npm = try #require(plan.first { $0.contains("redirecting npm") })
    #expect(npm.contains("macos-offload tools export npm") && npm.contains("--leave-on-ssd"))
    // Colima and the Android devices are copied back like any other image.
    #expect(try world.restore(["colima", "android-avd"]).contains { $0.contains("Verify restored copy of colima") })
    let copy = try engineTemporaryDirectory() + "/npm"
    _ = try world.actions.transferTool("npm", action: "export", path: copy, config: world.config, dryRun: false)
    _ = try world.restore(leave: true)
    #expect(world.saved() == nil && FileManager.default.fileExists(atPath: copy + "/file"))
}

@Test func aLinkedToolFolderDoesNotStopARestore() throws {
    for id in ["pip", "docker"] {
        let world = try ComponentWorld()
        _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", id, "go"]))
        let elsewhere = try engineTemporaryDirectory()
        try put(elsewhere + "/mine")
        let store = world.config.root + "/" + (world.saved()?.toolDirectories?[id] ?? "Tools/" + id)
        try FileManager.default.removeItem(atPath: store)
        try FileManager.default.createSymbolicLink(atPath: store, withDestinationPath: elsewhere)
        #expect(world.actions.restorePlan(config: world.config, only: nil).lines.contains { $0.contains(store) && $0.contains("left on the SSD") })
        let lines = try world.restore()
        #expect(lines.contains { $0.contains(store) && $0.contains("left on the SSD") && $0.contains("link") }, "\(lines)")
        #expect(world.saved() == nil && world.attached.isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: store) == elsewhere)
        #expect(FileManager.default.fileExists(atPath: elsewhere + "/mine"))
    }
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "pip"]))
    let store = world.config.root + "/Tools/pip.noindex"
    try FileManager.default.removeItem(atPath: store)
    try put(store)
    _ = try world.restore(["pip"])
    #expect(world.saved()?.components == ["archives"])
}

@Test func uninstallDoesNotCallALinkedToolFolderEmpty() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "gradle"]))
    let store = world.config.root + "/Tools/gradle"
    try FileManager.default.removeItem(atPath: store)
    try FileManager.default.createSymbolicLink(atPath: store, withDestinationPath: try engineTemporaryDirectory())
    let line = try #require(try world.remove(["gradle"]).first { $0.hasPrefix("Turn off gradle") })
    #expect(line.contains("is a link or damaged") && !line.contains("no files"))
}

// MARK: - the first setup, and doctor

@Test func theFirstSetupShowsEveryNameThatTheQuestionAccepts() throws {
    let world = try ComponentWorld()
    try put(world.config.home + "/Library/Caches/pip/file", String(repeating: "x", count: 3_000_000))
    let lines = try world.setup({ _ in }, answer: { $0.hasPrefix("Start?") ? "n" : "" })
    let question = try #require(lines.firstIndex { $0.hasPrefix("ASK Keep any") })
    let standard = Components.all.filter { $0.tier == .standard }
    for component in standard where Components.leftOut(component.id, config: world.config) == nil { #expect(lines[..<question].contains { $0.contains("(\(component.id))") }, "\(component.id)") }
    #expect(lines.contains { $0.contains("(pip)") && $0.hasSuffix("3 MB") })
    #expect(lines.contains { $0.contains("(go)") && !$0.contains("MB") })
}

@Test func aToolsOnlyInstallGetsNoSimulatorChecks() throws {
    func labels(_ ids: [String]) throws -> [String] {
        let world = try ComponentWorld()
        _ = try world.install(ComponentRequest(profile: .yolo, only: ids))
        return Doctor(runner: world.runner, actions: world.roomy).run(config: world.config, requireShims: false, validateSimctl: true).checks.map(\.label)
    }
    let tools = Components.all.filter { $0.tier == .yolo && !["xcode-apps", "runtimes", "runtime-image"].contains($0.id) }.map(\.id)
    for ids in [["mise"], ["nvm", "rustup", "go"], tools] {
        #expect(try !labels(ids).contains { $0.contains("simctl") || $0.contains("CoreSimulator") }, "\(ids)")
    }
    for id in ["archives", "runtime-installers", "xcode-apps"] {
        #expect(try labels(["mise", id]).contains { $0.contains("simctl") }, "\(id)")
    }
}
