import Foundation
import Testing
@testable import MacOSOffloadCore

/// launchd with one label: it remembers which file it loaded and what the file said then.
/// A stopped agent stays listed for a few more questions, as a real one does while it exits.
private final class FakeLaunchd: @unchecked Sendable {
    private struct State {
        var loaded: (path: String, plist: String)?
        var lingering = 0
        var refuses: @Sendable (String) -> Bool = { _ in false }
        var afterBootstrap: @Sendable () -> Void = {}
        var afterBootout: @Sendable () -> Void = {}
        var bootouts = 0
        var bootoutCode: Int32 = 0
        var refusesBootout = false
        var brokenPrints = 0
    }
    private let box = LockedBox(State())

    var running: String? { box.value.lingering > 0 ? nil : box.value.loaded?.plist }
    var bootouts: Int { box.value.bootouts }

    func refuse(_ rule: @escaping @Sendable (String) -> Bool) { box.update { $0.refuses = rule } }
    func afterBootstrap(_ work: @escaping @Sendable () -> Void) { box.update { $0.afterBootstrap = work } }
    func afterBootout(_ work: @escaping @Sendable () -> Void) { box.update { $0.afterBootout = work } }
    func answerBootout(_ code: Int32) { box.update { $0.bootoutCode = code } }
    func refuseBootout() { box.update { $0.refusesBootout = true } }
    func breakPrints(_ count: Int) { box.update { $0.brokenPrints = count } }
    func stop() { box.update { $0.loaded = nil } }
    func load(_ path: String) throws {
        let plist = try String(contentsOfFile: path, encoding: .utf8)
        box.update { $0.loaded = (path, plist) }
    }

    func handle(_ executable: String, _ arguments: [String]) -> ProcessResult? {
        guard executable == "/bin/launchctl" else { return nil }
        let missing = ProcessResult(exitCode: 113, stdout: "", stderr: "Could not find service")
        switch arguments.first {
        case "print":
            if box.value.brokenPrints > 0 {
                box.update { $0.brokenPrints -= 1 }
                return ProcessResult(exitCode: 1, stdout: "", stderr: "launchd did not answer")
            }
            box.update {
                guard $0.lingering > 0 else { return }
                $0.lingering -= 1
                if $0.lingering == 0 { $0.loaded = nil }
            }
            guard let loaded = box.value.loaded else { return missing }
            return ProcessResult(exitCode: 0, stdout: "x = {\n\tpath = \(loaded.path)\n\tstate = running\n}\n", stderr: "")
        case "bootout":
            guard box.value.loaded != nil else { return missing }
            if box.value.refusesBootout { return ProcessResult(exitCode: 5, stdout: "", stderr: "bootout failed") }
            box.update { $0.lingering = 3; $0.bootouts += 1 }
            box.value.afterBootout()
            return ProcessResult(exitCode: box.value.bootoutCode, stdout: "", stderr: "")
        case "bootstrap":
            guard let path = arguments.last, let plist = try? String(contentsOfFile: path, encoding: .utf8),
                  box.value.loaded == nil, !box.value.refuses(plist) else {
                return ProcessResult(exitCode: 5, stdout: "", stderr: "Bootstrap failed: 5: Input/output error")
            }
            box.update { $0.loaded = (path, plist) }
            box.value.afterBootstrap()
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        default: return nil
        }
    }
}

private let newTool = "/tmp/new-macos-offload"

/// An install of `archives` whose agent runs.
private func runningInstall(localData: Bool = false) throws -> (world: ComponentWorld, launchd: FakeLaunchd, agent: String) {
    let launchd = FakeLaunchd()
    let world = try ComponentWorld { launchd.handle($0, $1) }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    try launchd.load(world.config.mountUserLaunchAgentPath)
    if localData {
        world.detachAll()
        let path = world.config.mountArchivesMount
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        try "original".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    }
    return (world, launchd, try #require(launchd.running))
}

private func repair(_ world: ComponentWorld, tool: String = newTool) throws -> [String] {
    try world.actions.repair(config: world.config, toolPath: tool, scope: .user, load: true, dryRun: false, localData: .backupOnly)
}

@Test(arguments: [false, true])
func failedRepairStartsThePreviousAgentAgain(_ localData: Bool) throws {
    let (world, launchd, agent) = try runningInstall(localData: localData)
    launchd.refuse { $0.contains(newTool) }
    let error = #expect(throws: CommandError.self) { try repair(world) }
    #expect(launchd.running == agent)
    #expect(try String(contentsOfFile: world.config.mountUserLaunchAgentPath, encoding: .utf8) == agent)
    #expect(error?.message.contains("Restarted the previous agent") == true)
    try MountOperation.requireClear(world.config)
}

/// The usual repair writes the same file again, so there is nothing to restore but the process.
@Test func aRepairThatFailsOnceStartsTheUnchangedAgentAgain() throws {
    let (world, launchd, agent) = try runningInstall()
    let first = LockedBox(true)
    launchd.refuse { _ in
        defer { first.update { $0 = false } }
        return first.value
    }
    #expect(throws: CommandError.self) { try repair(world, tool: "/tmp/macos-offload") }
    #expect(launchd.running == agent)
}

@Test(arguments: [false, true])
func aRestartThatFailsTooIsReported(_ localData: Bool) throws {
    let (world, launchd, agent) = try runningInstall(localData: localData)
    launchd.refuse { _ in true }
    let error = #expect(throws: CommandError.self) { try repair(world) }
    #expect(launchd.running == nil)
    #expect(try String(contentsOfFile: world.config.mountUserLaunchAgentPath, encoding: .utf8) == agent)
    let message = try #require(error?.message)
    #expect(message.components(separatedBy: "Could not restart the previous agent").count == 2)
    #expect(message.contains("mounts repair --load"))
}

/// The new agent can start before a later step fails. It must not outlive the rollback.
@Test(arguments: [false, true])
func aFailureAfterTheNewAgentStartedBringsThePreviousOneBack(_ localData: Bool) throws {
    let (world, launchd, agent) = try runningInstall(localData: localData)
    let state = world.config.mountStatePath
    let started = LockedBox(0)
    launchd.afterBootstrap {
        started.update { $0 += 1 }
        guard started.value == 1 else { return }
        try? FileManager.default.removeItem(atPath: state)
        try? FileManager.default.createDirectory(atPath: state + "/block", withIntermediateDirectories: true)
    }
    #expect(throws: CommandError.self) { try repair(world) }
    try FileManager.default.removeItem(atPath: state)
    if (try? MountOperation.requireClear(world.config)) == nil {
        _ = try world.actions.recover(config: world.config, dryRun: false)
    }
    #expect(launchd.running == agent)
    #expect(try String(contentsOfFile: world.config.mountUserLaunchAgentPath, encoding: .utf8) == agent)
}

@Test(arguments: [false, true])
func aFirstInstallThatFailsAfterStartingItsAgentStopsIt(_ localData: Bool) throws {
    let launchd = FakeLaunchd()
    let world = try ComponentWorld { launchd.handle($0, $1) }
    let path = world.config.mountArchivesMount
    if localData {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try "original".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    }
    let state = world.config.mountStatePath
    launchd.afterBootstrap {
        try? FileManager.default.removeItem(atPath: state)
        try? FileManager.default.createDirectory(atPath: state + "/block", withIntermediateDirectories: true)
    }
    #expect(throws: CommandError.self) {
        try world.actions.install(config: world.config, toolPath: newTool, scope: .user, load: true, dryRun: false,
                                  components: ComponentRequest(only: ["archives"]), localData: .backupOnly)
    }
    try FileManager.default.removeItem(atPath: state)
    if (try? MountOperation.requireClear(world.config)) == nil {
        _ = try world.actions.recover(config: world.config, dryRun: false)
    }
    #expect(launchd.running == nil)
    #expect(!FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
    if localData { #expect(try String(contentsOfFile: path + "/marker", encoding: .utf8) == "original") }
}

/// 36 means that the stop is still in progress, 3 that the agent left on its own first.
@Test(arguments: [0, 3, 36] as [Int32])
func repairWaitsUntilTheOldAgentIsGone(_ bootoutCode: Int32) throws {
    let (world, launchd, _) = try runningInstall()
    launchd.answerBootout(bootoutCode)
    _ = try repair(world)
    #expect(launchd.running?.contains(newTool) == true)
}

@Test func uninstallWaitsUntilTheAgentIsGone() throws {
    let (world, launchd, _) = try runningInstall()
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: false)
    #expect(launchd.running == nil)
    #expect(world.saved() == nil)
}

/// The agent stops, then its file cannot be removed.
@Test(arguments: ["uninstall", "restore"])
func aFailedRemovalStartsTheAgentAgain(_ command: String) throws {
    let (world, launchd, agent) = try runningInstall()
    let folder = (world.config.mountUserLaunchAgentPath as NSString).deletingLastPathComponent
    launchd.afterBootout { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
    #expect(throws: CommandError.self) {
        if command == "uninstall" {
            _ = try world.actions.uninstall(config: world.config, scope: .user, unload: true, dryRun: false)
        } else {
            _ = try world.actions.restore(config: world.config, unload: true, dryRun: false, freeBytes: { _ in .max })
        }
    }
    #expect(launchd.bootouts == 1)
    if (try? MountOperation.requireClear(world.config)) == nil {
        _ = try world.actions.recover(config: world.config, dryRun: false)
    }
    #expect(launchd.running == agent)
    #expect(world.saved()?.components == ["archives"])
}

@Test func loadNeverStopsTheAgentOfAnotherHome() throws {
    let (world, launchd, _) = try runningInstall()
    let other = try engineTemporaryDirectory() + "/" + (world.config.mountUserLaunchAgentPath as NSString).lastPathComponent
    try "another home".write(toFile: other, atomically: true, encoding: .utf8)
    try launchd.load(other)
    #expect(throws: CommandError.self) { try repair(world) }
    #expect(launchd.running == "another home")
    #expect(launchd.bootouts == 0)
}

/// Makes the last step of an install fail, once its agent runs.
private func failAfterStart(_ launchd: FakeLaunchd, _ world: ComponentWorld) {
    let state = world.config.mountStatePath
    let done = LockedBox(false)
    launchd.afterBootstrap {
        guard !done.value else { return }
        done.update { $0 = true }
        try? FileManager.default.removeItem(atPath: state)
        try? FileManager.default.createDirectory(atPath: state + "/block", withIntermediateDirectories: true)
    }
}

private func recoverIfNeeded(_ world: ComponentWorld) throws {
    var folder: ObjCBool = false
    if FileManager.default.fileExists(atPath: world.config.mountStatePath, isDirectory: &folder), folder.boolValue {
        try FileManager.default.removeItem(atPath: world.config.mountStatePath)
    }
    if (try? MountOperation.requireClear(world.config)) == nil {
        _ = try world.actions.recover(config: world.config, dryRun: false)
    }
}

@Test(arguments: [false, true])
func anAgentThatDidNotRunBeforeIsStoppedAgain(_ localData: Bool) throws {
    let (world, launchd, agent) = try runningInstall(localData: localData)
    launchd.stop()
    failAfterStart(launchd, world)
    #expect(throws: (any Error).self) { try repair(world, tool: "/tmp/macos-offload") }
    try recoverIfNeeded(world)
    #expect(launchd.running == nil)
    #expect(try String(contentsOfFile: world.config.mountUserLaunchAgentPath, encoding: .utf8) == agent)
}

@Test func anAgentThatCannotBeStoppedStillGetsItsFileBack() throws {
    let (world, launchd, agent) = try runningInstall()
    launchd.refuseBootout()
    let error = #expect(throws: CommandError.self) { try repair(world) }
    #expect(launchd.running == agent)
    #expect(try String(contentsOfFile: world.config.mountUserLaunchAgentPath, encoding: .utf8) == agent)
    #expect(error?.message.contains("mounts repair --load") == true)
}

/// launchd still lists an agent that is on its way out. That is not a running agent.
@Test(arguments: [false, true])
func anAgentThatIsStillStoppingIsStartedAgain(_ localData: Bool) throws {
    let (world, launchd, agent) = try runningInstall(localData: localData)
    let once = LockedBox(true)
    launchd.afterBootout {
        if once.value { launchd.breakPrints(1) }
        once.update { $0 = false }
    }
    #expect(throws: CommandError.self) { try repair(world, tool: "/tmp/macos-offload") }
    #expect(launchd.running == agent)
}

/// The agent file was deleted by hand. There is nothing to restore, but the user has to know.
@Test(arguments: [false, true])
func aFailedRepairWithoutAnEarlierAgentFileCleansUp(_ localData: Bool) throws {
    let (world, launchd, _) = try runningInstall(localData: localData)
    try FileManager.default.removeItem(atPath: world.config.mountUserLaunchAgentPath)
    launchd.refuse { _ in true }
    let error = #expect(throws: CommandError.self) { try repair(world) }
    #expect(launchd.running == nil)
    #expect(!FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
    #expect(error?.message.contains("mounts repair --load") == true)
}

@Test func aNewAgentWithoutAnEarlierFileIsRemovedWhenRepairFails() throws {
    let (world, launchd, _) = try runningInstall()
    launchd.stop()
    try FileManager.default.removeItem(atPath: world.config.mountUserLaunchAgentPath)
    failAfterStart(launchd, world)
    #expect(throws: (any Error).self) { try repair(world) }
    #expect(launchd.running == nil)
    #expect(!FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
}

/// Power was lost before the journal was cleared, and the next login loaded the new agent.
@Test func recoverStopsAnAgentThatOnlyALoginStarted() throws {
    let launchd = FakeLaunchd()
    let world = try ComponentWorld { launchd.handle($0, $1) }
    let config = world.config
    try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
    let journal = try MountOperation(kind: .install, config: config, uuid: "local:" + config.root, previous: nil,
                                     mounts: Components.mounts(ids: ["archives"], config: config), table: [])
    try journal.save(config)
    let path = config.mountUserLaunchAgentPath
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try "new agent".write(toFile: path, atomically: true, encoding: .utf8)
    try launchd.load(path)
    _ = try world.actions.recover(config: config, dryRun: false)
    #expect(launchd.running == nil)
    #expect(!FileManager.default.fileExists(atPath: path))
    try MountOperation.requireClear(config)
}

/// A failure before the agent is touched must not restart it.
@Test func aFailureBeforeTheAgentStepLeavesItRunning() throws {
    let (world, launchd, agent) = try runningInstall(localData: true)
    world.failAttach = ["archives"]
    #expect(throws: CommandError.self) { try repair(world) }
    #expect(launchd.running == agent)
    #expect(launchd.bootouts == 0)
}

@Test func anAgentFileThatCannotBeRestoredIsReported() throws {
    let (world, launchd, _) = try runningInstall()
    let folder = (world.config.mountUserLaunchAgentPath as NSString).deletingLastPathComponent
    launchd.refuse { _ in true }
    launchd.afterBootout { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
    let error = #expect(throws: CommandError.self) { try repair(world) }
    #expect(error?.message.contains("Could not restore the previous agent") == true)
}

@Test func anAgentFileThatSomebodyChangedMeanwhileIsKeptAndReported() throws {
    let (world, launchd, _) = try runningInstall()
    let path = world.config.mountUserLaunchAgentPath
    launchd.refuse { _ in true }
    launchd.afterBootout { try? "edited".write(toFile: path, atomically: true, encoding: .utf8) }
    let error = #expect(throws: CommandError.self) { try repair(world) }
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "edited")
    #expect(error?.message.contains("Could not restore the previous agent") == true)
}

/// The agent runs, its file is gone, and removing the installation fails after the agent stopped.
@Test func aFailedRestoreWithoutAnAgentFileSaysThatTheAgentIsGone() throws {
    let (world, launchd, _) = try runningInstall()
    let path = world.config.mountUserLaunchAgentPath
    try FileManager.default.removeItem(atPath: path)
    // A folder in place of the file makes the removal fail.
    launchd.afterBootout { try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false) }
    let error = #expect(throws: CommandError.self) {
        try world.actions.restore(config: world.config, unload: true, dryRun: false, freeBytes: { _ in .max })
    }
    #expect(launchd.running == nil)
    #expect(error?.message.contains("previous agent file was already missing") == true)
}

@Test func recoveringAnUninstallKeepsAnAgentThatALoginStarted() throws {
    let (world, launchd, agent) = try runningInstall()
    let config = world.config
    var journal = try MountOperation(kind: .uninstall, config: config, uuid: "local:" + config.root, previous: world.saved(),
                                     mounts: Components.mounts(ids: ["archives"], config: config), table: world.state.mounts())
    journal.agentWasLoaded = false
    try journal.save(config)
    _ = try world.actions.recover(config: config, dryRun: false)
    #expect(launchd.running == agent)
    #expect(launchd.bootouts == 0)
}

nonisolated(unsafe) private var hangups: sig_atomic_t = 0

/// One at a time, because a signal goes to the whole process.
@Suite(.serialized) struct InterruptTests {
    /// Ctrl-C and a closed terminal arrive between the stop of the old agent and the start of the new
    /// one. SIGHUP stands for both, because other tests of this process use SIGINT.
    @Test(arguments: [false, true])
    func anInterruptWaitsUntilTheAgentRunsAgain(_ failsOnce: Bool) throws {
        let (world, launchd, _) = try runningInstall()
        // Stays installed: the default action would end the test process.
        InterruptHold.whenIdle { _ = signal(SIGHUP) { _ in hangups += 1 } }
        let before = hangups
        let early = LockedBox(false)
        let first = LockedBox(failsOnce)
        launchd.afterBootout { kill(getpid(), SIGHUP); usleep(20_000); early.update { $0 = $0 || hangups != before } }
        launchd.refuse { _ in
            early.update { $0 = $0 || hangups != before }
            defer { first.update { $0 = false } }
            return first.value
        }
        if failsOnce {
            #expect(throws: CommandError.self) { try repair(world) }
        } else {
            _ = try repair(world)
        }
        #expect(!early.value)
        #expect(launchd.running?.contains(newTool) == !failsOnce)
        // It is late, not lost.
        let deadline = Date().addingTimeInterval(5)
        while hangups == before, Date() < deadline { usleep(10_000) }
        #expect(hangups > before)
    }

    /// Comparing and deleting the original can take minutes. Ctrl-C must work again by then.
    @Test func anInterruptIsDeliveredBeforeTheOriginalIsDeleted() throws {
        let (world, launchd, _) = try runningInstall(localData: true)
        InterruptHold.whenIdle { _ = signal(SIGHUP) { _ in hangups += 1 } }
        let before = hangups
        launchd.afterBootout { kill(getpid(), SIGHUP) }
        let folder = (world.config.mountArchivesMount as NSString).deletingLastPathComponent
        let files = CommitWatcher()
        files.onStagedRemoval = {
            // Other tests can hold the signal for a moment too.
            let deadline = Date().addingTimeInterval(5)
            while hangups == before, Date() < deadline { usleep(10_000) }
            return hangups > before
        }
        let actions = MountActions(runner: world.actions.runner, fileManager: files, state: world.state, reserve: SpaceReserve(freeBytes: { _ in 0 }))
        _ = try actions.repair(config: world.config, toolPath: newTool, scope: .user, load: true, dryRun: false, localData: .backupOnly)
        #expect(files.delivered == true)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: folder).contains { $0.contains(".offload-") })
    }
}

private final class CommitWatcher: FileManager, @unchecked Sendable {
    var onStagedRemoval: () -> Bool = { true }
    var delivered: Bool?
    override func removeItem(atPath path: String) throws {
        if path.contains(".offload-") { delivered = onStagedRemoval() }
        try super.removeItem(atPath: path)
    }
}

@Test func statusSaysWhenTheAgentDoesNotRun() throws {
    let (world, launchd, _) = try runningInstall()
    func agent() -> DoctorCheck? {
        world.actions.status(config: world.config, scope: .user).checks.first { $0.label == "Mount agent is running" }
    }
    #expect(agent()?.status == .pass)
    launchd.stop()
    #expect(agent()?.status == .warn)
    #expect(agent()?.detail?.contains("mounts repair --load") == true)
}
