import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }

private func put(_ path: String, _ text: String = "x") throws {
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

private extension ComponentWorld {
    func mount(_ id: String) throws -> ManagedMount { try #require(Components.mounts(ids: [id], config: config).first) }

    func note(_ id: String) throws -> String {
        try #require(try actions.componentStatuses(config: config).first { $0.id == id }?.note)
    }

    /// Plain `mounts status` of a healthy install.
    func healthyStatus() throws -> [String] {
        let checks = [DoctorCheck(.pass, "Mount archives is mounted at " + config.mountArchivesMount)]
        return MountStatusFormatter.messages(for: MountStatusReport(checks: checks, components: try actions.componentStatuses(config: config)))
    }

    func setup(_ change: (inout Setup.Options) -> Void = { _ in }) throws -> [String] {
        let said = LockedBox([String]())
        var setup = Setup(runner: runner, ask: { _ in nil }, say: { line in said.update { $0.append(line) } })
        setup.actions = actions
        setup.applications = try engineTemporaryDirectory()
        var options = Setup.Options(toolPath: "/tmp/macos-offload")
        (options.load, options.shell, options.cleanCaches, options.yes, options.dryRun) = (false, false, false, true, true)
        change(&options)
        try setup.run(config: config, options: options)
        return said.value
    }
}

// MARK: - parts that nobody needs

@Test func statusDoesNotAdviseThePartsThatAnInstallLeavesOut() throws {
    let world = try ComponentWorld()
    _ = try world.install()
    let lines = try world.healthyStatus()
    #expect(lines.contains { $0.hasPrefix("NOTE not installed, risky") })
    #expect(!lines.contains { $0.contains("device-support-") || $0.hasPrefix("NOTE not installed:") }, "\(lines)")

    try put(world.mount("device-support-tvos").mountPoint + "/18.0/file")
    let found = try world.healthyStatus().filter { $0.hasPrefix("NOTE not installed:") }
    #expect(found == ["NOTE not installed: device-support-tvos. To add: macos-offload mounts install --only device-support-tvos"])
}

// MARK: - parts whose files are only on the SSD

@Test func deviceSupportOnTheDiskComesBackAfterAFullUninstall() throws {
    let world = try ComponentWorld()
    let id = "device-support-watchos"
    _ = try world.install(ComponentRequest(only: ["archives", id]))
    try put(world.mount(id).imagePath + "/bands/0")
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    #expect(world.saved() == nil)

    let setup = try world.setup()
    #expect(setup.contains { $0.contains("watchOS device support files (\(id))") }, "\(setup)")
    #expect(!setup.contains { $0.contains("tvOS") }, "\(setup)")
    let plan = world.actions.installPlan(config: world.config, request: .none, policy: .requireChoice).lines
    #expect(plan.contains { $0.contains("Use the files that are already on the SSD") && $0.contains(id) }, "\(plan)")
    _ = try world.install()
    #expect(world.attached.contains(id) && !world.attached.contains("device-support-tvos"))
}

@Test func aLaterSetupOffersDeviceSupportOnTheDisk() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    try put(world.mount("device-support-macos").imagePath + "/bands/0")
    #expect(try world.setup().contains { $0.hasPrefix("To add them:") && $0.contains("device-support-macos") && !$0.contains("tvos") })
}

@Test func componentsSaysWhetherItLookedAtTheSSD() throws {
    let world = try ComponentWorld()
    let id = "device-support-watchos"
    func note(_ root: String) throws -> String? {
        try world.actions.componentStatuses(config: world.config.replacingRoot(root)).first { $0.id == id }?.note
    }
    let install = "macos-offload mounts install --only \(id)"
    #expect(try note(world.config.root)?.contains("\(world.config.root) has no files of it") == true)
    try put(world.mount(id).imagePath + "/bands/0")
    let blind = try #require(try note(world.config.root + "/missing"))
    #expect(!blind.contains("has no files") && blind.contains("The SSD was not checked"), "\(blind)")
    #expect(blind.contains("macos-offload components --root PATH") && blind.contains(install), "\(blind)")
    #expect(try note(world.config.root) == nil)

    // The same while the disk of an install is away.
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let away = world.config.root + "-away"
    try fm.moveItem(atPath: world.config.root, toPath: away)
    defer { try? fm.moveItem(atPath: away, toPath: world.config.root) }
    #expect(try note(world.config.root) == blind)
}

// MARK: - parts whose folder cannot be used

@Test func theTrueReasonIsNamedForALinkedOrUnreadableFolder() throws {
    let world = try ComponentWorld()
    let elsewhere = try engineTemporaryDirectory()
    try put(elsewhere + "/18.0/file")
    let linked = try world.mount("device-support-tvos").mountPoint
    try fm.createDirectory(atPath: (linked as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: linked, withDestinationPath: elsewhere)
    let closed = try world.mount("device-support-visionos").mountPoint
    try put(closed + "/2.0/file")
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: closed)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed) }
    // Files on the SSD do not make the folder usable.
    try put(world.mount("device-support-visionos").imagePath + "/bands/0")

    let link = try world.note("device-support-tvos")
    #expect(link.contains(linked) && link.contains("link to \(elsewhere)"), "\(link)")
    let unreadable = try world.note("device-support-visionos")
    #expect(unreadable.contains(closed) && unreadable.contains("cannot be read"), "\(unreadable)")
    for note in [link, unreadable] { #expect(!note.contains("empty") && !note.contains("mounts install"), "\(note)") }
    #expect(try world.note("device-support-watchos").contains("macos-offload mounts install --only device-support-watchos"))

    let setup = try world.setup()
    #expect(setup.contains { $0.contains("visionOS device support files") && $0.contains(closed) && $0.contains("cannot be read") }, "\(setup)")
    #expect(setup.filter { $0.contains("tvOS device support files") }.count == 1, "\(setup)")

    let install = try world.install()
    #expect(!world.attached.contains("device-support-tvos") && !world.attached.contains("device-support-visionos"))
    for id in ["device-support-tvos", "device-support-visionos"] {
        #expect(install.contains { $0.hasPrefix("Skip \(id): ") }, "\(install)")
    }
    #expect(try !world.healthyStatus().contains { $0.contains("device-support-") })
}

// MARK: - the last step of a change between the runtime variants

@Test func thePrintedSwapKeepsWhatTheSameSetupAdds() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["runtimes"]))
    let saved = try #require(world.saved())
    try MountLifecycleFiles.write(configuration: saved.with(pinned: ["runtime-image", "runtime-installers"]), config: world.config, fileManager: .default)
    func line(_ add: [String]?) throws -> String {
        let lines = try world.setup { $0.add = add }.flatMap { $0.split(separator: "\n").map(String.init) }
        return try #require(lines.first { $0.contains("To move runtime-image to the SSD") }, "\(lines)")
    }
    let off = "mounts uninstall --only runtime-installers"
    #expect(try line(nil).contains(off))
    let added = try line(["runtime-installers"])
    #expect(!added.contains(off) && added.contains("mounts uninstall --only runtimes"), "\(added)")
}

// MARK: - terminals that are open

private let reopen = "Open a new terminal. Terminals that are open now still look for the removed wrappers."

@Test func removedWrappersAreFollowedByTheAdviceToOpenATerminal() throws {
    typealias Work = (ComponentWorld, Bool) throws -> [String]
    let whole: [(String, Work)] = [
        ("uninstall", { try $0.actions.uninstall(config: $0.config, scope: .user, unload: false, dryRun: $1) }),
        ("restore", { try $0.actions.restore(config: $0.config, leaveOnSSD: true, dryRun: $1, freeBytes: { _ in .max }) })
    ]
    let single: [(String, Work)] = [
        ("uninstall --only", { try $0.actions.uninstall(components: ComponentRequest(only: ["pip"]), config: $0.config, dryRun: $1) }),
        ("restore --only", { try $0.actions.restore(config: $0.config, only: ["pip"], dryRun: $1, freeBytes: { _ in .max }) })
    ]
    enum Kind: CaseIterable { case launcher, wrapper, shell, foreign, nothing }
    for (isWhole, works) in [(true, whole), (false, single)] {
        for (name, work) in works {
            for kind in Kind.allCases {
                let world = try ComponentWorld()
                _ = try world.install(ComponentRequest(only: ["archives", "pip"]))
                let folder = world.config.shimDirectory
                try? fm.removeItem(atPath: folder)
                switch kind {
                case .launcher:
                    try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
                    try fm.createSymbolicLink(atPath: folder + "/pip", withDestinationPath: "/tmp/macos-offload")
                case .wrapper: _ = try StorageActions(runner: world.runner).installShims(config: world.config, toolPath: "/tmp/macos-offload", dryRun: false)
                case .shell: try ShellSettings(config: world.config).install("/tmp/macos-offload")
                case .foreign: for file in ["pip", "xcrun"] { try put(folder + "/" + file, "mine") }
                case .nothing: break
                }
                let expected: Bool = isWhole ? [.launcher, .wrapper, .shell].contains(kind) : kind == .launcher
                let before = (try? fm.contentsOfDirectory(atPath: folder)) ?? []
                let plan = try work(world, true)
                #expect(plan.contains(reopen) == expected && (plan.last == reopen) == expected, "\(name), \(kind), dry run: \(plan)")
                #expect(((try? fm.contentsOfDirectory(atPath: folder)) ?? []).sorted() == before.sorted(), "\(name) \(kind)")
                #expect(fm.fileExists(atPath: world.config.home + "/.zshrc") == (kind == .shell))
                let done = try work(world, false)
                #expect(done.contains(reopen) == expected && (done.last == reopen) == expected, "\(name), \(kind): \(done)")
            }
        }
    }
}

/// The command prints more after the list of what it did.
@Test func theAdviceIsTheLastLineOfAFullUninstallOrRestore() throws {
    let tool = try #require(builtTool())
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    try fm.createDirectory(atPath: config.xcodeRoot, withIntermediateDirectories: true)
    // Without this file an install allocates 2 GiB.
    try Data([0]).write(to: URL(fileURLWithPath: config.spaceReservePath))
    try put(config.home + "/bin/pod", "#!/bin/sh\n")
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: config.home + "/bin/pod")
    func run(_ words: [String]) throws -> [String] {
        let place = ["--root", config.root, "--home", config.home]
        let environment = ["PATH": config.shimDirectory + ":" + config.home + "/bin:/usr/bin:/bin", "HOME": config.home]
        let result = try SystemCommandRunner().run(tool, arguments: words + place, environment: environment, timeoutSeconds: 60)
        try #require(result.exitCode == 0, "\(result)")
        return result.stdout.split(separator: "\n").map(String.init)
    }
    _ = try run(["mounts", "install", "--only", "cocoapods", "--scope", "user"])
    try put(config.root + "/Tools/cocoapods.noindex/file")
    for more in [["--dry-run"], []] {
        let lines = try run(["mounts", "uninstall"] + more)
        #expect(lines.contains { $0.contains("Your files are still on the SSD") })
        #expect(lines.last == reopen && lines.filter { $0.contains(reopen) }.count == 1, "\(lines)")
    }
    _ = try run(["mounts", "install", "--only", "cocoapods", "--scope", "user"])
    for more in [["--dry-run"], []] {
        let lines = try run(["mounts", "restore", "--leave-on-ssd"] + more)
        #expect(lines.last?.hasSuffix(reopen) == true && lines.filter { $0.contains(reopen) }.count == 1, "\(lines)")
    }
}
