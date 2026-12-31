import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private let host = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/SimLaunchHost.arm64.xpc/Contents/MacOS/SimLaunchHost.arm64"
private let endHost = "/bin/launchctl kill SIGKILL user/\(getuid())/com.apple.CoreSimulator.SimLaunchHost-arm64"

private let service = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc/Contents/MacOS/com.apple.CoreSimulator.CoreSimulatorService"
private let endService = "/bin/launchctl kill SIGTERM user/\(getuid())/com.apple.CoreSimulator.CoreSimulatorService"

/// One folder, usually a runtime that a simulator ran from: macOS refuses to let go of it.
private struct UsedRuntime {
    let seen = LockedBox(Seen())
    let world: ComponentWorld
    let runner: EngineRunner
    let steps = LockedBox<[String]>([])
    /// Runs when macOS refuses.
    let onRefusal = LockedBox<@Sendable () -> Void>({})

    /// `refusals` is how often macOS says no. Nil: until `releasedBy` ran, the end of the helper of the simulators.
    init(refusals: Int? = nil, running: [(Int, String)] = [(50, host)], components: [String] = ["runtimes", "archives"],
         stuck: String = "runtimes", releasedBy: String = endHost) throws {
        let (seen, world) = (seen, try ejectWorld(seen, components: components))
        self.world = world
        seen.update { $0.processes = [(111, "/bin/test")] + running }
        world.failEject = [stuck]
        let folder = try #require(Components.mounts(ids: [stuck], config: world.config).first).mountPoint
        let (left, onRefusal) = (LockedBox(refusals), onRefusal)
        runner = EngineRunner { exe, args in
            if ([exe] + args).joined(separator: " ") == releasedBy, refusals == nil { world.failEject = [] }
            if args.first == "eject", args.last == folder, let now = left.value {
                left.update { $0 = now - 1 }
                if now <= 1 { world.failEject = [] }
                if now > 0 {
                    onRefusal.value()
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "Resource busy")
                }
            }
            return try? world.runner.run(exe, arguments: args, environment: [:])
        }
    }

    func eject(patience: TimeInterval = 5, preparation: TimeInterval = 0, serviceHome: String? = nil, isStopped: @escaping @Sendable () -> Bool = { false }) throws -> [String] {
        var actions = MountActions(runner: runner, state: world.state, probe: StaticMountProbe(dead: []))
        actions.ejectPatience = 0
        actions.systemPatience = patience
        actions.preparationPatience = preparation
        actions.serviceHome = serviceHome ?? world.config.home
        actions.isStopped = isStopped
        actions.diskSiblings = { _, _ in [] }
        if let xcodes = world.xcodes { actions.xcodes = xcodes }
        actions.onStep = { [steps] step in steps.update { $0.append(step) } }
        return try actions.eject(config: world.config, dryRun: false)
    }
    /// Every other command that closes images.
    func actions(serviceHome: String? = nil) -> MountActions {
        var actions = MountActions(runner: runner, state: world.state, probe: StaticMountProbe(dead: []))
        actions.ejectPatience = 1
        actions.serviceHome = serviceHome ?? world.config.home
        if let xcodes = world.xcodes { actions.xcodes = xcodes }
        return actions
    }
    var ends: Int { runner.commands.filter { $0 == endHost }.count }
    var serviceEnds: Int { runner.commands.filter { $0 == endService }.count }
}

@Test func ejectEndsTheSimulatorHelperThatKeepsAUsedRuntime() throws {
    let used = try UsedRuntime()
    _ = try used.eject()
    #expect(used.world.attached.isEmpty)
    #expect(used.ends == 1)
    #expect(!used.runner.commands.contains { $0.contains("force") })
}

/// Seen on macOS 27.0: after a simulator ran from the SSD, uninstall stopped halfway with "Resource busy".
@Test(arguments: ["uninstall", "uninstall --only", "compact --detach", "restore"])
func everyCommandThatClosesAUsedRuntimeEndsItsHelper(command: String) throws {
    let used = try UsedRuntime(running: [(50, host), (51, service)])
    let (actions, config) = (used.actions(), used.world.config)
    try used.world.giveImagesASize()
    switch command {
    case "uninstall": _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    case "uninstall --only": _ = try actions.uninstall(components: ComponentRequest(profile: nil, only: ["runtimes"]), config: config, dryRun: false)
    case "compact --detach": _ = try actions.compact(config: config, only: ["runtimes"], dryRun: false, detach: true)
    default: _ = try actions.restore(config: config, only: ["runtimes"], unload: false, leaveOnSSD: true, dryRun: false)
    }
    // Compact mounts the runtime again. The service sees it only after another start.
    #expect(used.serviceEnds == (command == "compact --detach" ? 2 : 1))
    #expect(used.ends == 1)
    #expect(!used.runner.commands.contains { $0.contains("force") })
}

@Test func aDryRunAndAnotherHomeLeaveTheSimulatorServiceAlone() throws {
    let used = try UsedRuntime(refusals: 0, running: [(50, host), (51, service)])
    _ = try used.actions().uninstall(config: used.world.config, scope: .user, unload: false, dryRun: true)
    #expect(used.serviceEnds + used.ends == 0)
    used.world.failEject = []
    _ = try used.actions(serviceHome: "/Users/somebody-else").uninstall(config: used.world.config, scope: .user, unload: false, dryRun: false)
    #expect(used.serviceEnds + used.ends == 0)
}

/// Seen on macOS 26: Apple's service keeps the folder of the runtimes open as long as it runs.
@Test func ejectEndsTheSimulatorServiceThatKeepsTheRuntimes() throws {
    let used = try UsedRuntime(running: [(50, service)], releasedBy: endService)
    _ = try used.eject()
    #expect(used.world.attached.isEmpty)
    #expect(used.serviceEnds == 1)
    #expect(!used.steps.value.contains { $0.contains("still using") }, "\(used.steps.value)")
}

/// Without the service a simulator ends. While macOS prepares the runtime, the end of it does not help.
@Test(arguments: ["launchd_sim", "simctl", "update_dyld_sim_shared_cache"])
func theSimulatorServiceStaysWhileItIsNeeded(program: String) throws {
    let used = try UsedRuntime(refusals: 9, running: [(50, service), (51, host)])
    let runtime = used.world.config.home + "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/"
    used.seen.update { $0.processes.append((52, program.hasPrefix("update") ? runtime + program : program)) }
    _ = try used.eject()
    #expect(used.world.attached.isEmpty)
    #expect(used.serviceEnds == 0)
    #expect(used.ends == 0)
}

/// Seen on macOS 26: the preparation ended 3 seconds before the eject gave up, and nobody had ended the
/// service yet.
@Test func ejectWaitsUntilMacOSHasPreparedTheRuntimeAndThenEndsTheService() throws {
    let used = try UsedRuntime(running: [(50, service)], releasedBy: endService)
    let tool = used.world.config.home + "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/update_dyld_sim_shared_cache"
    let seen = used.seen
    seen.update { $0.processes.append((60, tool)) }
    let start = Date()
    let timer = DispatchSource.makeTimerSource()
    timer.schedule(deadline: .now() + 6)
    timer.setEventHandler { seen.update { $0.processes.removeAll { $0.1 == tool } } }
    timer.resume()
    defer { timer.cancel() }
    // Shorter than the preparation.
    _ = try used.eject(patience: 2, preparation: 60)
    #expect(Date().timeIntervalSince(start) >= 5)
    #expect(used.world.attached.isEmpty)
    #expect(used.serviceEnds == 1)
    #expect(used.steps.value.filter { $0.contains("macOS is preparing a simulator runtime") }.count == 1, "\(used.steps.value)")
}

/// The service belongs to the person at the Mac, not to another home.
@Test func anotherHomeLeavesTheSimulatorServiceAlone() throws {
    let used = try UsedRuntime(refusals: 9, running: [(50, service), (51, host)])
    _ = try used.eject(serviceHome: "/Users/somebody-else")
    #expect(used.serviceEnds == 0)
    #expect(used.ends == 0)
}

/// Seen on macOS 27: the parts of macOS let go of the runtime after 45 seconds.
@Test func ejectWaitsForMacOSToLetGoOfAUsedRuntimeAndSaysSo() throws {
    let used = try UsedRuntime(refusals: 20, running: [])
    _ = try used.eject(patience: 30)
    #expect(used.world.attached.isEmpty)
    #expect(used.ends == 0)
    #expect(used.steps.value.filter { $0.contains("macOS is still using the simulator runtimes") }.count == 1)
}

/// Seen on macOS 26: after a build it kept the Xcode for 14 seconds, and nobody else had a file open.
@Test(arguments: ["xcode-apps", "archives"]) func ejectWaitsForMacOSToLetGoOfAnyFolder(stuck: String) throws {
    let components = ["xcode-apps", "archives"]
    let used = try UsedRuntime(refusals: 20, running: [], components: components, stuck: stuck)
    _ = try used.eject(patience: 30)
    #expect(used.world.attached.isEmpty)
    #expect(used.steps.value.filter { $0.contains("macOS is still using \(stuck). Waiting up to 30 seconds") }.count == 1, "\(used.steps.value)")

    let never = try UsedRuntime(refusals: 1_000, running: [], components: components, stuck: stuck)
    let error = try #require(#expect(throws: CommandError.self) { try never.eject(patience: 0) })
    #expect(error.message.contains("A system process keeps \(stuck) in use. Try again in a few minutes."), "\(error.message)")
    #expect(error.message.contains("Everything is mounted again."))
}

/// The simulator can be one that has nothing on the SSD. Its helper is the same.
@Test func aRunningSimulatorKeepsItsHelper() throws {
    let used = try UsedRuntime(refusals: 9, running: [(50, host), (51, "launchd_sim")])
    _ = try used.eject()
    #expect(used.world.attached.isEmpty)
    #expect(used.ends == 0)
}

@Test func anEjectThatGivesUpNamesTheWorkOfMacOSInTheRuntime() throws {
    let used = try UsedRuntime(refusals: 1_000, running: [])
    let tool = used.world.config.home + "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/update_dyld_sim_shared_cache"
    used.seen.update { $0.processes.append((60, tool)) }
    let error = try #require(#expect(throws: CommandError.self) { try used.eject(patience: 0) })
    #expect(error.exitCode == 75)
    #expect(error.message.contains("macOS is still preparing a simulator runtime: update_dyld_sim_shared_cache (PID 60)"))
    #expect(error.message.contains("Everything is mounted again."))
}

/// Waiting is only for macOS. A program of the user does not end by itself.
@Test func ejectDoesNotWaitForAProgramThatOpensTheRuntimeMeanwhile() throws {
    let used = try UsedRuntime(refusals: 1_000, running: [])
    let folder = used.world.config.home + "/Library/Developer/CoreSimulator/Profiles/Runtimes"
    let seen = used.seen
    used.onRefusal.update { $0 = { seen.update { $0.processes = [(70, "/opt/editor")]; $0.files = [(70, ["5 0x1 \(folder)/x"])] } } }
    let start = Date()
    let error = try #require(#expect(throws: CommandError.self) { try used.eject(patience: 60) })
    #expect(error.message.contains("quit it: editor (PID 70)"))
    #expect(Date().timeIntervalSince(start) < 20)
}

/// The Xcode on the SSD closes after the runtimes, so it has no time left in a round that waits for one.
@Test(arguments: [["runtimes", "xcode-apps"], ["runtimes", "xcode-apps", "archives"]])
func ejectAlsoWaitsForARuntimeWhenXcodeIsOnTheSSD(_ components: [String]) throws {
    let used = try UsedRuntime(components: components)
    _ = try used.eject(patience: 30)
    #expect(used.world.attached.isEmpty)
    #expect(used.ends == 1)

    let stuck = try UsedRuntime(refusals: 1_000, running: [], components: components)
    let error = try #require(#expect(throws: CommandError.self) { try stuck.eject(patience: 0) })
    #expect(!error.message.contains("out of time"), "\(error.message)")
}

/// It can be in a device set that this tool does not know. It does not end by itself.
@Test func aSimulatorThatUsesTheRuntimeIsNamedAtOnce() throws {
    let used = try UsedRuntime(refusals: 1_000, running: [(50, host)])
    let system = used.world.config.home + "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot"
    used.seen.update { $0.processes += [(51, system + "/sbin/launchd_sim")] }
    let start = Date()
    let error = try #require(#expect(throws: CommandError.self) { try used.eject(patience: 60) })
    #expect(error.message.contains("Shut down the simulators") && !error.message.contains("preparing"), "\(error.message)")
    #expect(Date().timeIntervalSince(start) < 20)
    #expect(used.ends == 0)
}

/// One with an internal runtime keeps the helper, and so the runtime on the SSD.
@Test func theSimulatorThatKeepsTheHelperIsNamed() throws {
    let used = try UsedRuntime(refusals: 1_000, running: [(50, host), (51, "launchd_sim")])
    let error = try #require(#expect(throws: CommandError.self) { try used.eject(patience: 0) })
    #expect(error.message.contains("Shut down the simulators"), "\(error.message)")
}

/// Ctrl-C while it waits: the other images are closed already and have to come back first.
@Test func aStoppedEjectMountsTheImagesAgain() throws {
    let used = try UsedRuntime(refusals: 1_000, running: [])
    let (stopped, held) = (LockedBox(false), LockedBox(false))
    used.onRefusal.update { $0 = {
        var action = sigaction()
        sigaction(SIGINT, nil, &action)
        let isDefault = unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == 0
        held.update { $0 = !isDefault }
        stopped.update { $0 = true }
    } }
    let start = Date()
    let error = try #require(#expect(throws: CommandError.self) { try used.eject(patience: 60) { stopped.value } })
    #expect(held.value, "Ctrl-C ends the process at once")
    #expect(error.message.contains("Everything is mounted again."), "\(error.message)")
    #expect(Date().timeIntervalSince(start) < 20)
}
