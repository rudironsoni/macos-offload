import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private let restart = "/bin/launchctl kill SIGTERM user/\(getuid())/com.apple.CoreSimulator.CoreSimulatorService"

/// Measured on macOS 27: Apple's service reads the runtimes only when it starts. `simctl list` shows a
/// runtime that came later, and every simulator with it fails.
private struct ServiceLab {
    let seen = LockedBox(Seen())
    let world: ComponentWorld
    let runtimes: ManagedMount

    init(components: [String] = ["runtimes", "archives"]) throws {
        world = try ejectWorld(seen, components: components)
        runtimes = Components.mounts(ids: ["runtimes"], config: world.config)[0]
        seen.update { $0.processes = [(111, "/bin/test")] }
    }

    var actions: MountActions {
        var actions = world.actions
        actions.serviceHome = world.config.home
        return actions
    }
    func agent(_ actions: MountActions? = nil) -> AgentLifecycle {
        AgentLifecycle(config: world.config, actions: actions ?? self.actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    }
    var restarts: Int { world.runner.commands.filter { $0 == restart }.count }
}

@Test func theServiceStartsAgainWhenTheRuntimesReturn() throws {
    let lab = try ServiceLab()
    let agent = lab.agent()
    try agent.reconcile()
    #expect(lab.restarts == 0)
    lab.world.detachAll()
    try agent.reconcile()
    #expect(lab.restarts == 1)
    // Only once for each return.
    try agent.reconcile()
    try agent.poll()
    #expect(lab.restarts == 1)
}

@Test func otherPartsAndAnotherHomeLeaveTheServiceAlone() throws {
    let other = try ServiceLab(components: ["archives"])
    other.world.detachAll()
    try other.agent().reconcile()
    #expect(other.restarts == 0)

    // The service reads the folder of the real user only.
    let elsewhere = try ServiceLab()
    elsewhere.world.detachAll()
    let agent = elsewhere.agent(elsewhere.world.actions)
    try agent.reconcile()
    try agent.poll()
    #expect(elsewhere.restarts == 0)
}

/// A restart would end them. Another agent can be the one that sees them end.
@Test(arguments: ["launchd_sim", "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild", "/Applications/Xcode.app/Contents/Developer/usr/bin/simctl"])
func theServiceWaitsForARunningSimulatorOrBuild(_ program: String) throws {
    let lab = try ServiceLab()
    lab.seen.update { $0.processes.append((50, program)) }
    lab.world.detachAll()
    try lab.agent().reconcile()
    try lab.agent().poll()
    #expect(lab.restarts == 0)
    lab.seen.update { $0.processes.removeAll { $0.0 == 50 } }
    let agent = lab.agent()
    try agent.poll()
    try agent.poll()
    #expect(lab.restarts == 1)
}

@Test(arguments: [false, true]) func anImportedRuntimeIsUsableAtOnceOrSaysWhen(_ isRunning: Bool) throws {
    let lab = try ServiceLab()
    let source = lab.world.config.home + "/iOS 27.2.simruntime"
    try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
    try "x".write(toFile: source + "/marker", atomically: true, encoding: .utf8)
    try FileManager.default.createDirectory(atPath: lab.runtimes.mountPoint, withIntermediateDirectories: true)
    chmod(lab.runtimes.mountPoint, 0o755)
    if isRunning { lab.seen.update { $0.processes.append((50, "launchd_sim")) } }
    var tool = XcodesCompatibilityActions(runner: lab.world.runner)
    tool.saver = lab.actions
    _ = try tool.importRuntime(source, config: lab.world.config, dryRun: true)
    #expect(lab.restarts == 0)
    let text = try tool.importRuntime(source, config: lab.world.config, dryRun: false).joined(separator: "\n")
    #expect(lab.restarts == (isRunning ? 0 : 1))
    #expect(text.contains("Shut down the simulators") == isRunning, "\(text)")
}

/// Answers for Apple's command that prepares a runtime, and passes on everything else.
private struct PreparingRunner: CommandRunning {
    let base: CommandRunning
    var onPrepare: @Sendable ([String], [String: String]) -> ProcessResult

    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        try run(executable, arguments: arguments, environment: environment, timeoutSeconds: 300)
    }
    func run(_ executable: String, arguments: [String], environment: [String: String], timeoutSeconds: TimeInterval) throws -> ProcessResult {
        guard executable == "/usr/bin/xcrun", arguments.contains("dyld_shared_cache") else {
            return try base.run(executable, arguments: arguments, environment: environment, timeoutSeconds: timeoutSeconds)
        }
        return onPrepare(arguments, environment)
    }
}

private struct Preparation {
    let text: String, steps: [String], requests: [[String]], restartsBefore: [Int], lockWasFree: [Bool], developer: [String?]
}

/// Imports a runtime with Apple's identifier while an Xcode is there.
private func importAndPrepare(_ lab: ServiceLab, answer: ProcessResult = ProcessResult(exitCode: 0, stdout: "", stderr: ""),
                              saver: MountActions? = nil, ownCache: Bool = false) throws -> Preparation {
    let config = lab.world.config
    let source = config.home + "/iOS 27.2.simruntime"
    try FileManager.default.createDirectory(atPath: source + "/Contents", withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2"], format: .xml, options: 0)
        .write(to: URL(fileURLWithPath: source + "/Contents/Info.plist"))
    if ownCache {
        let caches = source + "/Contents/Resources/RuntimeRoot/System/Library/Caches/com.apple.dyld"
        try FileManager.default.createDirectory(atPath: caches, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: caches + "/dyld_sim_shared_cache_arm64", contents: Data("cache".utf8))
    }
    try FileManager.default.createDirectory(atPath: lab.runtimes.mountPoint, withIntermediateDirectories: true)
    chmod(lab.runtimes.mountPoint, 0o755)
    let applications = try engineTemporaryDirectory()
    let tools = applications + "/Xcode.app/Contents/Developer/usr/bin"
    try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: tools + "/simctl", contents: Data(), attributes: [.posixPermissions: 0o755])

    let seen = LockedBox<[(arguments: [String], restarts: Int, free: Bool, developer: String?)]>([])
    let steps = LockedBox<[String]>([])
    let runner = PreparingRunner(base: lab.world.runner) { arguments, environment in
        let lock = open(config.mountLockPath, O_RDWR)
        let isFree = lock < 0 || flock(lock, LOCK_EX | LOCK_NB) == 0
        close(lock)
        seen.update { $0.append((arguments, lab.restarts, isFree, environment["DEVELOPER_DIR"])) }
        return answer
    }
    var tool = XcodesCompatibilityActions(runner: runner, environment: [:])
    tool.places = XcodePlaces(links: [], applications: applications)
    tool.saver = saver ?? lab.actions
    tool.onStep = { line in steps.update { $0.append(line) } }
    let text = try tool.importRuntime(source, config: config, dryRun: false).joined(separator: "\n")
    return Preparation(text: text, steps: steps.value, requests: seen.value.map(\.arguments), restartsBefore: seen.value.map(\.restarts),
                       lockWasFree: seen.value.map(\.free), developer: seen.value.map { $0.developer.map { ($0 as NSString).lastPathComponent } })
}

/// Without the library cache that macOS makes, the first start of a copied runtime takes several times as long.
@Test func anImportedRuntimeIsPreparedForItsFirstStart() throws {
    let done = try importAndPrepare(try ServiceLab())
    #expect(done.requests == [["simctl", "runtime", "dyld_shared_cache", "update", "com.apple.CoreSimulator.SimRuntime.iOS-27-2"]])
    // Before its restart the service does not know the runtime.
    #expect(done.restartsBefore == [1])
    // The agent and an eject need the lock, and this takes minutes.
    #expect(done.lockWasFree == [true])
    #expect(done.developer == ["Developer"])
    #expect(done.steps.contains { $0.contains("iOS 27.2") && $0.contains("minutes") }, "\(done.steps)")
    #expect(!done.text.contains("could not prepare"), "\(done.text)")
}

@Test func aRuntimeThatMacOSDoesNotPrepareIsStillImported() throws {
    let lab = try ServiceLab()
    let done = try importAndPrepare(lab, answer: ProcessResult(exitCode: 1, stdout: "", stderr: "Unknown operation\nmore"))
    #expect(done.text.contains("Copied iOS 27.2.simruntime") || FileManager.default.fileExists(atPath: lab.runtimes.mountPoint + "/iOS 27.2.simruntime/Contents/Info.plist"))
    #expect(done.text.contains("macOS could not prepare iOS 27.2") && done.text.contains("Unknown operation"), "\(done.text)")
    #expect(done.text.contains("first start"), "\(done.text)")
}

@Test func nothingIsPreparedDuringASimulatorOrForAnotherHome() throws {
    let busy = try ServiceLab()
    busy.seen.update { $0.processes.append((50, "launchd_sim")) }
    #expect(try importAndPrepare(busy).requests.isEmpty)
    let other = try ServiceLab()
    #expect(try importAndPrepare(other, saver: other.world.actions).requests.isEmpty)
}

/// Since Xcode 27 a runtime comes with its library cache, and the tool of macOS that makes one does nothing.
@Test func aRuntimeWithItsOwnLibraryCacheIsNotPrepared() throws {
    let done = try importAndPrepare(try ServiceLab(), ownCache: true)
    #expect(done.requests.isEmpty)
    #expect(!done.steps.contains { $0.contains("prepares") }, "\(done.steps)")
    #expect(!done.text.contains("could not prepare"), "\(done.text)")
}
