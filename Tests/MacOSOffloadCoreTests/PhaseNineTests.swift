import Foundation
import Testing
@testable import MacOSOffloadCore

private let oldID = "11111111-2222-3333-4444-555555555555"
private let newID = "66666666-7777-8888-9999-000000000000"

@Test(arguments: ["list","ambiguous","create","invalid","boot","bootstatus","spawn","io","shutdown","delete","ok"])
func phaseNineReplacementRequiresSuccessBeforeRemovingOriginal(_ failure: String) throws {
    let runner = EngineRunner { _,args in
        let verb = args[1]
        if verb == failure { return ProcessResult(exitCode: 70, stdout: "", stderr: "failed \(verb)") }
        let device = #"{"name":"Sample","udid":"\#(oldID)","state":"Booted"}"#
        let list = failure == "ambiguous" ? device + "," + device : device
        let values = ["list":"{\"devices\":{\"runtime\":[\(list)]}}","create":failure == "invalid" ? "garbage" : newID,
                      "spawn":"responsive"]
        return ProcessResult(exitCode: 0, stdout: values[verb] ?? "", stderr: "")
    }
    let actions = SimulatorActions(runner: runner)
    func reset() throws {
        _ = try actions.reset(name:"Sample",deviceType:"phone",runtime:"runtime",boot:true,verify:true,
                              bootTimeoutSeconds:1,screenshotPath:"/tmp/unused")
    }
    if failure == "ok" { try reset() } else { #expect(throws: (any Error).self) { try reset() } }
    let log = runner.commands
    #expect(!log.contains { $0.hasSuffix("delete Sample") || $0.hasSuffix("shutdown Sample") })
    if ["list","ambiguous"].contains(failure) { #expect(log.count == 1) }
    if ["ok","delete"].contains(failure) {
        #expect(log.last?.hasSuffix("delete " + oldID) == true)
        #expect(log.dropLast().last?.hasSuffix("shutdown " + oldID) == true)
        #expect(log.dropLast(2).last?.contains("screenshot") == true)
    } else { #expect(!log.contains { $0.contains(" delete ") }) }
}

@Test func phaseNineUserVerificationIsInCI() throws {
    let ci = try String(contentsOfFile: ".github/workflows/ci.yml", encoding: .utf8)
    #expect(ci.contains("verify-user-image"))
    let script = try String(contentsOfFile: "scripts/verify-user-image.sh", encoding: .utf8)
    #expect(script.contains("mounts verify --mode user"))
    #expect(script.contains("mktemp") && script.contains("APFS"))
    #expect(!script.contains("--load") && !script.contains("e2e"))
}

@Test func phaseNineLockedVolumeWaitsForUnlockAndNeverAttaches() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let saved = MountConfiguration(rootPath: c.root, volumeUUID: "LOCKED-ID", volumeRelativePath: "lab", components: ["archives"])
    try MountLifecycleFiles.write(configuration: saved, config: c, fileManager: .default)
    let runner = EngineRunner { _,args in
        if args == ["info", "-plist", "LOCKED-ID"] {
            return diskInfo(["VolumeUUID": "LOCKED-ID", "FileVault": true, "Locked": true, "MountPoint": ""])
        }
        return nil
    }
    let actions = MountActions(runner: runner, state: FakeMountState())
    let failure = #expect(throws: CommandError.self) { try actions.reconcile(config: c, dryRun: false, createImages: true) }
    #expect(failure?.exitCode == 69 && failure?.message.contains("unlock") == true)
    #expect(MountLifecycleFiles.loadSnapshot(config: c,fileManager: .default)?.state == .waitingForVolume)
    #expect(!runner.commands.contains { $0.contains("attach") || $0.contains("unlock") })
    #expect(!FileManager.default.fileExists(atPath: c.xcodeRoot))
    let report = actions.status(config: c, scope: .user)
    #expect(report.checks.contains { $0.detail?.contains("unlock") == true })
    #expect(report.lifecycle?.state == .waitingForVolume)
    #expect(report.components?.filter(\.installed).map(\.id) == ["archives"])
}

@Test(arguments: ["detached","preview","attached","unexpected","failure","read-only","mismatch","unknown","race"])
func phaseNineCompactOnlyVerifiedDetachedImages(_ mode:String) throws {
    let (c,_) = try engineFixture()
    let ids = mode == "read-only" ? ["runtime-image"] : ["device-support","previews"]
    let saved = MountConfiguration(rootPath:c.root,volumeUUID:mode == "mismatch" ? "wrong" : "local:" + c.root,components:ids)
    try MountLifecycleFiles.write(configuration:saved,config:c,fileManager:.default)
    let mounts = Components.mounts(ids:ids,config:c)
    for mount in mounts where !mount.readOnlyRuntime {
        try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true)
        try writeCapacity(ComponentWorld.capacity, of: mount.imagePath)
    }
    struct State: MountStateReading {
        let mode:String
        let mount:ManagedMount
        let counter = LockedBox(0)
        func mounts() throws -> [MountEntry] {
            mode == "unexpected" ? [MountEntry(device:"/dev/other", mountPoint:mount.mountPoint,fileSystem:"apfs",ownersIgnored:false)] : []
        }
        func attachments() throws -> [DiskImageAttachment] {
            if mode == "unknown" { throw MountStateError.attachments("unreadable") }
            counter.update { $0 += 1 }
            if mode == "attached" || (mode == "race" && counter.value > 1) {
                return [DiskImageAttachment(imagePath:mount.imagePath, devices:["/dev/disk991"], mountPoints:[])]
            }
            return []
        }
    }
    let runner = EngineRunner { _,args in
        if mode == "failure" && args.first == "compact" { return ProcessResult(exitCode:2,stdout:"",stderr:"busy") }
        return nil
    }
    var actions = MountActions(runner:runner,state:State(mode:mode,mount:mode == "race" ? mounts.first! : mounts.last!))
    actions.isStopped = { false }
    func execute() throws -> [String] { try actions.compact(config:c,only:nil,dryRun:mode == "preview") }
    if ["preview","detached"].contains(mode) {
        #expect(try execute().count == 2)
    } else { #expect(throws: CommandError.self) { try execute() } }
    #expect(runner.commands.filter { $0.contains(" compact ") }.count == (mode == "detached" ? 2 : mode == "failure" ? 1 : 0))
    #expect(!runner.commands.contains { $0.contains(" detach ") || $0.contains(" eject ") })
}

@Test func phaseNineUnsupportedComponentsFailBeforeActivation() throws {
    let future = Component(id: "future", title: "Future", tier: .standard, whenUnplugged: "", minimumMacOS: 30) { _ in [] }
    #expect(throws: CommandError.self) { try Components.requireSupported(["future"], catalogue: [future], major: 29) }
    try Components.requireSupported(["future"], catalogue: [future], major: 30)
    try Components.requireSupported([], catalogue: [future], major: 29)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func phaseNineRealImageSurvivesCompaction() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["device-support"], config: c).first)
    defer {
        if (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                            dryRun: false, components: ComponentRequest(only: [mount.id]))
    try #require(actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    let marker = URL(fileURLWithPath: mount.mountPoint + "/marker")
    let data = Data(UUID().uuidString.utf8)
    try data.write(to: marker)
    #expect(throws: CommandError.self) { try actions.compact(config: c, only: nil, dryRun: false) }
    _ = try actions.unmount(managedMount: mount, dryRun: false)
    _ = try actions.compact(config: c, only: [mount.id], dryRun: false)
    _ = try actions.reconcile(config: c, dryRun: false, createImages: false)
    #expect(try Data(contentsOf: marker) == data)
    _ = try actions.uninstall(config: c, scope: .user, unload: false, dryRun: false)
}

@Test func phaseNineWorkflowPassesPathsAsData() throws {
    let workflow = try String(contentsOfFile: ".github/workflows/verify-mounts.yml", encoding: .utf8)
    let script = try #require(workflow.components(separatedBy: "run: |").last)
    #expect(!script.contains("$" + "{{ inputs."))
}
