import Foundation
import Testing
@testable import MacOSOffloadCore

@Test(arguments: ["mount", "unmount", "retired"])
func preReleaseLegacyCommandsRejectOtherBackends(_ command: String) throws {
    let (c, _) = try engineFixture()
    let runner = EngineRunner { exe, _ in
        if exe == "/sbin/mount" {
            return ProcessResult(exitCode: 0, stdout: "/dev/disk919s1 on \(c.deviceMount) (apfs, local)\n", stderr: "")
        }
        return nil
    }
    let actions = StorageActions(runner: runner)
    #expect(throws: CommandError.self) {
        if command == "mount" {
            _ = try actions.mount(.devices, config: c, dryRun: false)
        } else {
            _ = try actions.unmount(command == "retired" ? .caches : .devices, config: c, dryRun: false)
        }
    }
    #expect(!runner.commands.contains { $0.contains(" eject ") || $0.contains(" detach ") })
}

@Test(arguments: ["directory", "parent", "link"])
func preReleaseReserveRefusesUnexpectedObjects(_ kind: String) throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let fm = FileManager.default
    let target = try engineTemporaryDirectory()
    if kind == "parent" {
        try fm.createSymbolicLink(atPath: c.xcodeRoot, withDestinationPath: target)
        try Data([1]).write(to: URL(fileURLWithPath: c.spaceReservePath))
    } else {
        try fm.createDirectory(atPath: c.xcodeRoot, withIntermediateDirectories: false)
        if kind == "directory" {
            try fm.createDirectory(atPath: c.spaceReservePath, withIntermediateDirectories: false)
            try Data([1]).write(to: URL(fileURLWithPath: c.spaceReservePath + "/marker"))
        } else {
            try fm.createSymbolicLink(atPath: c.spaceReservePath, withDestinationPath: target)
        }
    }
    let reserve = SpaceReserve(freeBytes: { _ in 0 })
    #expect(throws: CommandError.self) { try reserve.ensure(config: c, dryRun: false) }
    #expect(throws: CommandError.self) { try reserve.release(config: c, dryRun: false) }
    #expect(fm.fileExists(atPath: c.spaceReservePath))
}

@Test func preReleaseSimctlAppArgumentIsNotAProfilesOverride() throws {
    let (c, _) = try engineFixture()
    let mounts = Components.mounts(ids: ["runtime-image"], config: c)
    let args = ["launch", "booted", "example.app", "--profiles", "demo"]
    let plan = WrapperRunner.plan(.simctl, arguments: args, config: c, environment: [:], mounts: mounts) { c }
    guard case .exec(_, let command, _, _) = plan else { Issue.record("unexpected refusal"); return }
    #expect(command == ["simctl", "--profiles", c.imageProfiles] + args)
}

@Test func preReleaseSimctlRuntimeHelpSkipsStorage() throws {
    let (c, _) = try engineFixture()
    let mounts = Components.mounts(ids: ["runtime-image"], config: c)
    for args in [["--version"], ["--set", "/tmp/devices", "help"], ["list", "devicetypes"]] {
        _ = WrapperRunner.plan(.xcrun, arguments: ["simctl"] + args, config: c, environment: [:], mounts: mounts) {
            Issue.record("queried SSD for \(args)")
            return c
        }
    }
}

@Test(arguments: ["other-image", "busy", "unknown", "changed"])
func preReleaseFormatRequiresExclusiveVerifiedAttachment(_ scenario: String) throws {
    let path = try engineTemporaryDirectory() + "/Fresh.sparsebundle"
    let attempted = LockedBox(false)
    let runner = EngineRunner { exe, args in
        if args.starts(with: ["image", "create", "blank", "--format"]) {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        if args.starts(with: ["image", "attach"]) {
            return ProcessResult(exitCode: 0, stdout: "/dev/disk917\n", stderr: "")
        }
        if exe == "/usr/bin/hdiutil" && args == ["info"] {
            if scenario == "unknown" { return ProcessResult(exitCode: 1, stdout: "", stderr: "inventory unavailable") }
            let foreign = scenario == "other-image" || (scenario == "changed" && attempted.value)
            return ProcessResult(exitCode: 0,
                stdout: "image-path      : \(foreign ? path + ".other" : path)\n/dev/disk917\tGUID_partition_scheme\t\n", stderr: "")
        }
        if exe == "/sbin/newfs_apfs" {
            attempted.update { $0 = true }
            return ProcessResult(exitCode: 1, stdout: "", stderr: "format interrupted")
        }
        if args.first == "eject" { return ProcessResult(exitCode: 1, stdout: "", stderr: "busy") }
        return nil
    }
    #expect(throws: CommandError.self) {
        try DiskImageTool(runner: runner).create(imagePath: path, size: "1g", volumeName: "Scratch")
    }
    #expect(attempted.value == (scenario == "busy" || scenario == "changed"))
    if scenario != "busy" { #expect(!runner.commands.contains { $0.contains(" eject ") }) }
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(DiskImageTool.firstDevice(in: "/dev/disk\n") == nil)
}

@Test func preReleaseLifecycleLockRejectsLinkedParent() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let outside = try engineTemporaryDirectory()
    try FileManager.default.createSymbolicLink(atPath: c.home + "/Library", withDestinationPath: outside)
    #expect(throws: CommandError.self) {
        try MountLifecycleFiles.withLock(config: c, fileManager: .default) { }
    }
    #expect(try StorageTransfer.entries(outside).isEmpty)
}

@Test func preReleaseRecoveryAcceptsSavedRootAfterRelocation() throws {
    let (c, _) = try engineFixture()
    let moved = c.replacingRoot(try engineTemporaryDirectory())
    let previous = MountConfiguration(rootPath: c.root, volumeUUID: "SSD", volumeRelativePath: "", components: ["pip"])
    try MountLifecycleFiles.write(configuration: previous, config: c, fileManager: .default)
    let operation = try MountOperation(kind: .uninstall, config: moved, uuid: "SSD", previous: previous,
                                       mounts: [], table: [], components: ["pip"])
    try operation.save(moved)
    let runner = EngineRunner { _, args in
        if args.first == "info" {
            return ProcessResult(exitCode: 0, stdout: "Volume UUID: SSD\nMount Point: \(moved.root)\n", stderr: "")
        }
        return nil
    }
    let actions = MountActions(runner: runner, state: FakeMountState())
    _ = try actions.recover(config: c, dryRun: true)
    _ = try actions.recover(config: c, dryRun: false)
    try MountOperation.requireClear(c)
}

@Test func preReleaseInitRefusesWrongVolumeAndLinkedFolders() throws {
    for linked in [false, true] {
        let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        if linked {
            try FileManager.default.createSymbolicLink(atPath: c.xcodeRoot, withDestinationPath: try engineTemporaryDirectory())
        } else {
            try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: c.root, volumeUUID: "WRONG"),
                                          config: c, fileManager: .default)
        }
        #expect(throws: CommandError.self) {
            try StorageActions(runner: EngineRunner()).initialize(config: c, createImages: false, dryRun: false)
        }
        #expect(!FileManager.default.fileExists(atPath: c.tmp))
    }
}

@Test func preReleaseShimsDoNotOverwriteUserScripts() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = StorageActions(runner: EngineRunner())
    let fm = FileManager.default
    try fm.createDirectory(atPath: c.shimDirectory, withIntermediateDirectories: true)
    let original = "#!/bin/sh\necho mine\n"
    try original.write(toFile: c.xcodebuildShim, atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) {
        try actions.installShims(config: c, toolPath: "/tmp/macos-offload", dryRun: false)
    }
    #expect(!fm.fileExists(atPath: c.xcrunShim))
    #expect(try String(contentsOfFile: c.xcodebuildShim, encoding: .utf8) == original)
}

@Test func preReleaseShimsUpgradeUnedited033AndCurrentScripts() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = StorageActions(runner: EngineRunner())
    try FileManager.default.createDirectory(atPath: c.shimDirectory, withIntermediateDirectories: true)
    let old = "#!/bin/zsh\nset -euo pipefail\n\nexec /tmp/offload wrap-simctl --root \(c.root.shellQuoted) --home \(c.home.shellQuoted) \"$@\""
    try old.write(toFile: c.simctlShim, atomically: true, encoding: .utf8)
    for tool in ["/tmp/offload", "/tmp/updated"] {
        _ = try actions.installShims(config: c, toolPath: tool, dryRun: false)
        #expect(try String(contentsOfFile: c.simctlShim, encoding: .utf8) == ShimTemplates.simctl(toolPath: tool, config: c))
    }
}

@Test func preReleaseUninstallNeverTraversesLinkedLaunchAgents() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let fm = FileManager.default
    try fm.createDirectory(atPath: c.home + "/Library", withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: c.home + "/Library/LaunchAgents", withDestinationPath: try engineTemporaryDirectory())
    try Data([1]).write(to: URL(fileURLWithPath: c.mountUserLaunchAgentPath))
    #expect(throws: CommandError.self) {
        try MountActions(runner: EngineRunner(), state: FakeMountState()).uninstall(config: c, scope: .user, unload: false, dryRun: false)
    }
    #expect(fm.fileExists(atPath: c.mountUserLaunchAgentPath))
}

@Test func preReleaseUninstallPreservesConfigurationForUnmountedAttachment() throws {
    let (c, _) = try engineFixture()
    let saved = MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ["devices"])
    try MountLifecycleFiles.write(configuration: saved, config: c, fileManager: .default)
    let state = FakeMountState(attachments: [
        DiskImageAttachment(imagePath: c.deviceStoreImage, devices: ["/dev/disk918"], mountPoints: [])
    ])
    let runner = EngineRunner()
    let actions = MountActions(runner: runner, state: state)
    #expect(throws: CommandError.self) {
        try actions.uninstall(config: c, scope: .user, unload: false, dryRun: false)
    }
    #expect(try MountLifecycleFiles.loadConfiguration(config: c, fileManager: .default) == saved)
    #expect(!runner.commands.contains { $0.contains("eject force") })
}

@Test func preReleaseCompactRechecksImageIdentity() throws {
    let (c, _) = try engineFixture()
    let saved = MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ["devices"])
    try MountLifecycleFiles.write(configuration: saved, config: c, fileManager: .default)
    struct Swapped: MountStateReading {
        let path: String
        let changed = LockedBox(false)
        func mounts() throws -> [MountEntry] { [] }
        func attachments() throws -> [DiskImageAttachment] {
            if !changed.value {
                changed.update { $0 = true }
                try FileManager.default.moveItem(atPath: path, toPath: path + ".original")
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            }
            return []
        }
    }
    let runner = EngineRunner()
    let actions = MountActions(runner: runner, state: Swapped(path: c.deviceStoreImage))
    #expect(throws: CommandError.self) { try actions.compact(config: c, only: nil, dryRun: false) }
    #expect(!runner.commands.contains { $0.contains(" compact ") })
}

@Test func preReleaseJournalRejectsRedirectedAgentDirectory() throws {
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let fm = FileManager.default
    let agents = c.home + "/Library/LaunchAgents"
    let outside = try engineTemporaryDirectory()
    try fm.createDirectory(atPath: agents, withIntermediateDirectories: true)
    try Data([1]).write(to: URL(fileURLWithPath: c.mountUserLaunchAgentPath))
    func operation() throws -> MountOperation {
        try MountOperation(kind: .uninstall, config: c, uuid: "local:" + c.root, previous: nil,
                           mounts: [], table: [], components: ["pip"])
    }
    try fm.createDirectory(atPath: c.applicationSupportDirectory, withIntermediateDirectories: true)
    try operation().save(c)
    try fm.moveItem(atPath: agents, toPath: agents + ".prior")
    try fm.createSymbolicLink(atPath: agents, withDestinationPath: outside)
    #expect(throws: CommandError.self) { try operation() }
    let actions = MountActions(runner: EngineRunner(), state: FakeMountState())
    #expect(throws: CommandError.self) { try actions.recover(config: c, dryRun: false) }
    #expect(throws: CommandError.self) {
        try StorageActions(runner: EngineRunner()).installLaunchd(
            config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false)
    }
    #expect(try StorageTransfer.entries(outside).isEmpty)
    #expect(fm.fileExists(atPath: MountOperation.path(c)))
}

@Test func preReleaseDoctorRejectsLinkedRuntimeDMG() throws {
    let (c, _) = try engineFixture()
    let saved = MountConfiguration(rootPath: c.root, volumeUUID: "local:" + c.root, components: ["runtime-image"])
    try MountLifecycleFiles.write(configuration: saved, config: c, fileManager: .default)
    let image = try #require(Components.mounts(ids: ["runtime-image"], config: c).first?.imagePath)
    try FileManager.default.createDirectory(atPath: c.runtimeInstallers, withIntermediateDirectories: true)
    try Data([1]).write(to: URL(fileURLWithPath: image + ".real"))
    try FileManager.default.createSymbolicLink(atPath: image, withDestinationPath: image + ".real")
    let actions = MountActions(runner: EngineRunner(), state: FakeMountState())
    let checks = actions.mountChecks(config: c, scope: .user, includeLaunchd: false)
    #expect(checks.contains { $0.status == .fail && $0.detail?.contains(image) == true })
    #expect(!checks.contains { $0.status == .pass && $0.label == "Apple runtime DMG exists" })
}
