import Foundation
import Testing
@testable import MacOSOffloadCore

private let host = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/SimLaunchHost.arm64.xpc/Contents/MacOS/SimLaunchHost.arm64"
private let endHost = "/bin/launchctl kill SIGKILL user/\(getuid())/com.apple.CoreSimulator.SimLaunchHost-arm64"

/// A runtime that a simulator ran from: macOS refuses to let go of it.
private struct UsedRuntime {
    let seen = LockedBox(Seen())
    let world: ComponentWorld
    let runner: EngineRunner
    let steps = LockedBox<[String]>([])
    /// Runs when macOS refuses.
    let onRefusal = LockedBox<@Sendable () -> Void>({})

    /// `refusals` is how often macOS says no. Nil: until the helper of the simulators ended.
    init(refusals: Int? = nil, running: [(Int, String)] = [(50, host)]) throws {
        let (seen, world) = (seen, try ejectWorld(seen, components: ["runtimes", "archives"]))
        self.world = world
        seen.update { $0.processes = [(111, "/bin/test")] + running }
        world.failEject = ["runtimes"]
        let (left, onRefusal) = (LockedBox(refusals), onRefusal)
        runner = EngineRunner { exe, args in
            if ([exe] + args).joined(separator: " ") == endHost, refusals == nil { world.failEject = [] }
            if args.first == "eject", let last = args.last, last.hasSuffix("/Profiles/Runtimes"), let now = left.value {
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

    func eject(patience: TimeInterval = 5) throws -> [String] {
        var actions = MountActions(runner: runner, state: world.state, probe: StaticMountProbe(dead: []))
        actions.ejectPatience = 0
        actions.runtimePatience = patience
        actions.diskSiblings = { _, _ in [] }
        if let xcodes = world.xcodes { actions.xcodes = xcodes }
        actions.onStep = { [steps] step in steps.update { $0.append(step) } }
        return try actions.eject(config: world.config, dryRun: false)
    }
    var ends: Int { runner.commands.filter { $0 == endHost }.count }
}

@Test func ejectEndsTheSimulatorHelperThatKeepsAUsedRuntime() throws {
    let used = try UsedRuntime()
    _ = try used.eject()
    #expect(used.world.attached.isEmpty)
    #expect(used.ends == 1)
    #expect(!used.runner.commands.contains { $0.contains("force") })
}

/// Seen on macOS 27: the parts of macOS let go of the runtime after 45 seconds.
@Test func ejectWaitsForMacOSToLetGoOfAUsedRuntimeAndSaysSo() throws {
    let used = try UsedRuntime(refusals: 20, running: [])
    _ = try used.eject(patience: 30)
    #expect(used.world.attached.isEmpty)
    #expect(used.ends == 0)
    #expect(used.steps.value.filter { $0.contains("macOS is still using the simulator runtimes") }.count == 1)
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
