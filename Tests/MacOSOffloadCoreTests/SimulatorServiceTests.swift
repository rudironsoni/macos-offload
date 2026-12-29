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
