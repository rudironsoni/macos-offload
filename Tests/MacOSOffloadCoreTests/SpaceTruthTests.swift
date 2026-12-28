import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }

private func fill(_ path: String, megabytes: Int) throws {
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(repeating: 7, count: megabytes * 1_000_000).write(to: URL(fileURLWithPath: path))
}

private func inode(_ path: String) throws -> UInt64? { try StorageTransfer.info(path)?.st_ino }

/// What setup says in a fake world, up to the last question.
private func setupLines(_ world: ComponentWorld, applications: String? = nil, _ change: (inout Setup.Options) -> Void = { _ in }) throws -> [String] {
    var said: [String] = []
    var setup = Setup(runner: world.runner, ask: { $0.hasPrefix("Start?") ? "n" : "" }, say: { said.append($0) })
    setup.actions = world.actions
    setup.applications = try applications ?? engineTemporaryDirectory()
    var options = Setup.Options(toolPath: "/tmp/macos-offload")
    options.load = false
    change(&options)
    do { try setup.run(config: world.config, options: options) } catch let error as CommandError {
        guard error.message.hasPrefix("Stopped") else { throw error }
    }
    return said
}

// MARK: - files with several names

@Test func aFileWithSeveralNamesIsCountedOnce() throws {
    let folder = try engineTemporaryDirectory()
    try fill(folder + "/a", megabytes: 5)
    for name in ["b", "c", "d"] { try fm.linkItem(atPath: folder + "/a", toPath: folder + "/" + name) }
    #expect((5_000_000..<6_000_000).contains(DiskUsage.bytes(folder)))
    #expect(try (5_000_000..<6_000_000).contains(StorageTransfer.measure(folder).bytes))
}

@Test func aCopyKeepsHardLinks() throws {
    let source = try engineTemporaryDirectory(), copy = try engineTemporaryDirectory(), outside = try engineTemporaryDirectory()
    try fill(source + "/a", megabytes: 1)
    try fm.createDirectory(atPath: source + "/deep/er", withIntermediateDirectories: true)
    try fm.linkItem(atPath: source + "/a", toPath: source + "/deep/er/b")
    try fm.linkItem(atPath: source + "/a", toPath: outside + "/elsewhere")
    // A locked file refuses new names until it is unlocked.
    try fill(source + "/locked", megabytes: 1)
    try fm.linkItem(atPath: source + "/locked", toPath: source + "/deep/locked")
    #expect(chflags(source + "/locked", UInt32(UF_IMMUTABLE)) == 0)
    defer { for folder in [source, copy] { _ = chflags(folder + "/locked", 0) } }

    try StorageTransfer.copy(source, to: copy)

    #expect(try inode(copy + "/a") == inode(copy + "/deep/er/b"))
    #expect(try inode(copy + "/locked") == inode(copy + "/deep/locked"))
    #expect(try inode(copy + "/a") != inode(source + "/a"))
    let locked = try #require(try StorageTransfer.info(copy + "/locked"))
    #expect(locked.st_nlink == 2 && locked.st_flags & UInt32(UF_IMMUTABLE) != 0)
    #expect(try StorageTransfer.info(copy + "/a")?.st_nlink == 2)

    // The same bytes in two files instead of one are not the same folder.
    try StorageTransfer.verify(source, copy, links: true)
    try fm.removeItem(atPath: copy + "/deep/er/b")
    try fm.copyItem(atPath: copy + "/a", toPath: copy + "/deep/er/b")
    try StorageTransfer.verify(source, copy)
    #expect(throws: CommandError.self) { try StorageTransfer.verify(source, copy, links: true) }
}

// MARK: - simulator runtimes

private let runtimeList = """
{"0A1B2C3D-0000-4000-8000-000000000001": {"identifier": "0A1B2C3D-0000-4000-8000-000000000001", "deletable": true, "kind": "Disk Image",
  "platformIdentifier": "com.apple.platform.iphonesimulator", "version": "26.1", "build": "23B80", "sizeBytes": 8100000000, "state": "Ready",
  "path": "/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime/x.asset/AssetData/Restore/y.dmg"},
 "0A1B2C3D-0000-4000-8000-000000000002": {"platformIdentifier": "com.apple.platform.watchsimulator", "version": "26.0", "sizeBytes": 4200000000}}
"""

private func runtimeWorld(_ answer: ProcessResult) throws -> ComponentWorld {
    try ComponentWorld { executable, arguments in
        executable == "/usr/bin/xcrun" && arguments == ["simctl", "runtime", "list", "-j"] ? answer : nil
    }
}

@Test func setupAndDoctorNameTheRuntimesThatStay() throws {
    let world = try runtimeWorld(ProcessResult(exitCode: 0, stdout: runtimeList, stderr: ""))
    func check(_ lines: [String], _ place: Comment) {
        #expect(lines.contains { $0.hasPrefix("Simulator runtimes use ") && $0.contains("internal disk") }, place)
        #expect(lines.contains { $0.contains("iOS 26.1") && $0.contains("0A1B2C3D-0000-4000-8000-000000000001") && $0.hasSuffix("8.1 GB") }, place)
        #expect(lines.contains { $0.contains("watchOS 26.0") && $0.hasSuffix("4.2 GB") }, place)
        #expect(lines.contains { $0.contains("xcrun simctl runtime list") && $0.contains("xcrun simctl runtime delete ID") }, place)
    }
    check(try setupLines(world), "setup")
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let doctor = Doctor(runner: world.runner, actions: world.actions).run(config: world.config, requireShims: false, validateSimctl: true)
    check(doctor.runtimes?.lines ?? [], "doctor")
    #expect(Doctor(runner: world.runner, actions: world.actions).run(config: world.config, requireShims: false, validateSimctl: false).runtimes == nil)
    #expect(!world.runner.commands.contains { $0.contains("runtime delete") })
    // The fast status never asks.
    let asked = world.runner.commands.filter { $0.contains("runtime list") }.count
    _ = world.status()
    #expect(world.runner.commands.filter { $0.contains("runtime list") }.count == asked)
}

@Test func missingRuntimesAreNoFailure() throws {
    for answer in [ProcessResult(exitCode: 72, stdout: "", stderr: "xcrun: error"), ProcessResult(exitCode: 0, stdout: "not json", stderr: ""),
                   ProcessResult(exitCode: 0, stdout: "{}", stderr: ""), ProcessResult(exitCode: 0, stdout: "[1]", stderr: "")] {
        #expect(SimulatorRuntimeSpace.read(try runtimeWorld(answer).runner, folders: []) == nil)
    }
    // No question, no dialog, when macOS has no developer tools.
    let runner = EngineRunner { executable, _ in executable == "/usr/bin/xcode-select" ? ProcessResult(exitCode: 2, stdout: "", stderr: "") : nil }
    #expect(SimulatorRuntimeSpace.read(runner, folders: []) == nil && !runner.commands.contains { $0.contains("xcrun") })
}

@Test func theAssetsOfTheRuntimesCountOnce() throws {
    let assets = try engineTemporaryDirectory()
    try fill(assets + "/iOS.dmg", megabytes: 60)
    try fill(assets + "/cache", megabytes: 10)
    func read(_ path: String) throws -> SimulatorRuntimeSpace? {
        let list = #"{"A": {"platformIdentifier": "com.apple.platform.iphonesimulator", "version": "1", "sizeBytes": 60000000, "path": "\#(path)"}}"#
        return SimulatorRuntimeSpace.read(try runtimeWorld(ProcessResult(exitCode: 0, stdout: list, stderr: "")).runner, folders: [assets])
    }
    #expect((70_000_000..<72_000_000).contains(try #require(try read(assets + "/iOS.dmg")).totalBytes))
    #expect((130_000_000..<132_000_000).contains(try #require(try read("/elsewhere/iOS.dmg")).totalBytes))
    // Without a selected Xcode there is no list, but the files are there.
    let silent = SimulatorRuntimeSpace.read(try runtimeWorld(ProcessResult(exitCode: 72, stdout: "", stderr: "")).runner, folders: [assets])
    #expect(silent?.runtimes.isEmpty == true && silent?.lines.first?.contains("70 MB") == true)
}

// MARK: - folders that Xcode keeps elsewhere

private func locationWorld(_ values: [String: String]) throws -> ComponentWorld {
    let world = try ComponentWorld { executable, arguments in
        guard executable == "/usr/bin/defaults", arguments.first == "read", let key = arguments.last else { return nil }
        return values[key].map { ProcessResult(exitCode: 0, stdout: $0 + "\n", stderr: "") } ?? ProcessResult(exitCode: 1, stdout: "", stderr: "")
    }
    try fm.createDirectory(atPath: world.config.home + "/Library/Preferences", withIntermediateDirectories: true)
    try Data().write(to: URL(fileURLWithPath: world.config.home + "/Library/Preferences/com.apple.dt.Xcode.plist"))
    return world
}

@Test func aFolderThatXcodeKeepsElsewhereIsReported() throws {
    let elsewhere = try engineTemporaryDirectory()
    try fill(elsewhere + "/App/file", megabytes: 3)
    let world = try locationWorld(["IDECustomDerivedDataLocation": elsewhere, "IDECustomDistributionArchivesLocation": "Build"])
    func check(_ lines: [String], _ place: Comment) {
        #expect(lines.contains { $0.hasPrefix("Xcode keeps DerivedData in \(elsewhere) (3 MB)") && $0.contains("does not free that space") }, place)
        #expect(lines.contains { $0.hasPrefix("Xcode keeps Archives in ") && $0.contains("Build") }, place)
    }
    check(try setupLines(world), "setup")
    check(world.actions.installPlan(config: world.config, request: .none, policy: .migrate).lines, "plan")
    #expect(!world.actions.installPlan(config: world.config, request: ComponentRequest(only: ["previews"]), policy: .migrate).lines.contains { $0.hasPrefix("Xcode keeps") })
    _ = try world.install(ComponentRequest(only: ["derived-data"]))
    let warnings = Doctor(runner: world.runner, actions: world.actions).run(config: world.config, requireShims: false, validateSimctl: false).checks.filter { $0.status == .warn }
    #expect(warnings.contains { $0.detail?.contains(elsewhere) == true })
    #expect(!warnings.contains { $0.detail?.contains("Archives") == true })
    #expect(world.runner.commands.filter { $0.contains("defaults") }.allSatisfy { $0.contains("defaults read ") })
}

@Test func theUsualFolderInXcodeIsNotReported() throws {
    let world = try locationWorld([:])
    #expect(XcodeLocations.places(["derived-data", "archives"], config: world.config, runner: world.runner).isEmpty)
    let same = try locationWorld(["IDECustomDerivedDataLocation": "~/Library/Developer/Xcode/DerivedData/"])
    #expect(XcodeLocations.places(["derived-data"], config: same.config, runner: same.runner).isEmpty)
}

// MARK: - stores that share files with projects, and virtual disks

@Test func planComponentsAndSetupNameWhatNeedsCare() throws {
    let world = try ComponentWorld()
    let vms = ["orbstack", "docker", "colima", "android-avd"]
    for id in vms { #expect(Components.note(id)?.contains("One unplug while it runs can destroy") == true, "\(id)") }
    for id in ["uv", "bun", "pnpm"] { #expect(Components.note(id)?.contains("--except \(id)") == true, "\(id)") }
    #expect(Components.note("archives") == nil)
    #expect(try world.actions.componentStatuses(config: world.config).first { $0.id == "docker" }?.note == Components.note("docker"))

    func plan(_ ids: [String]) -> [String] {
        world.actions.installPlan(config: world.config, request: ComponentRequest(profile: .yolo, only: ids), policy: .migrate).lines
    }
    for id in vms { #expect(plan([id]).contains { $0.contains(id) && $0.contains("One unplug") }, "\(id)") }
    #expect(plan(["pnpm"]).contains { $0.contains("full copies") && $0.contains("--except pnpm") })
    #expect(!plan(["uv", "bun", "archives"]).contains { $0.contains("full copies") || $0.contains("One unplug") })
    #expect(try !setupLines(world).contains { $0.contains("full copies") })

    try fill(world.config.home + "/.cache/uv/file", megabytes: 2)
    #expect(plan(["uv", "bun"]).contains { $0.contains("full copies") && $0.contains("--except uv") && !$0.contains("bun") })
    try fill(world.config.home + "/.bun/install/cache/file", megabytes: 2)
    let lines = try setupLines(world)
    #expect(lines.contains { $0.contains("full copies") && $0.contains("--except uv,bun") })
    #expect(lines.contains { $0.contains("~/.cache/uv") && $0.contains("can free less") })
    #expect(try !setupLines(world) { $0.except = ["uv", "bun"] }.contains { $0.contains("full copies") })
    // The default still moves them.
    #expect(try Components.select(.none).filter { ["uv", "bun"].contains($0) } == ["uv", "bun"])
    #expect(try setupLines(world) { $0.add = ["colima"] }.contains { $0.contains("One unplug") && $0.contains("colima") })
}

// MARK: - device support of the other platforms

private let otherSupport = ["device-support-watchos", "device-support-tvos", "device-support-visionos", "device-support-macos"]

@Test func deviceSupportOfEveryPlatformIsInANewInstallOnly() throws {
    let world = try ComponentWorld()
    let old = ["devices", "derived-data", "archives", "device-support", "previews", "test-devices", "uv"]
    let config = world.config
    #expect(Components.mounts(ids: otherSupport, config: config).map(\.mountPoint)
        == ["watchOS", "tvOS", "visionOS", "macOS"].map { config.home + "/Library/Developer/Xcode/\($0) DeviceSupport" })
    for id in otherSupport {
        #expect(Components.component(id)?.data == .rebuildable && Components.component(id)?.tier == .standard, "\(id)")
    }
    _ = try world.install()
    #expect(Set(otherSupport).isSubset(of: world.attached))

    let existing = try ComponentWorld()
    _ = try existing.install(ComponentRequest(only: old))
    let before = existing.attached
    _ = try existing.install()
    _ = try existing.actions.repair(config: existing.config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false)
    _ = try existing.actions.reconcile(config: existing.config, dryRun: false)
    #expect(existing.attached == before && existing.saved()?.components == old)
    for id in otherSupport {
        let folder = try #require(Components.mounts(ids: [id], config: existing.config).first).mountPoint
        #expect(!fm.fileExists(atPath: folder), "\(id)")
    }
}

// MARK: - after the move

@Test func aSmallGainPointsAtLocalSnapshots() {
    let gb: Int64 = 1_000_000_000
    for gain in [0, 1, 30] as [Int64] {
        let line = StorageSpace.change(before: 10 * gb, after: (10 + gain) * gb, moved: 50 * gb)
        #expect(line?.contains("snapshots") == true && line?.contains("tmutil listlocalsnapshots /") == true, "\(gain)")
        #expect(line?.contains("delete") == false)
    }
    #expect(StorageSpace.change(before: 10 * gb, after: 58 * gb, moved: 50 * gb)?.contains("snapshot") == false)
    #expect(StorageSpace.change(before: 10 * gb, after: 9 * gb)?.contains("snapshot") == false)
}

@Test func theSpeedIsOnlyShownWhenItMeansSomething() {
    #expect(CopySpeed(bytes: 900_000_000, seconds: 90).line == nil)
    #expect(CopySpeed(bytes: 5_000_000_000, seconds: 10).line == "Copied to the SSD at 500 MB/s")
    let slow = CopySpeed(bytes: 2_000_000_000, seconds: 50).line
    #expect(slow?.contains("40 MB/s") == true && slow?.contains("slow") == true && slow?.contains("cable") == true)
}

/// The blocks are reserved, not written, so the file costs no time.
@Test func anInstallReportsTheSpeedOfItsCopy() throws {
    let world = try ComponentWorld()
    let folder = world.config.mountArchivesMount
    try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try SpaceReserve.preallocate(path: folder + "/big", bytes: CopySpeed.minimumBytes + 1_000_000)
    let actions = try world.install(ComponentRequest(only: ["archives"]), localData: .backupOnly)
    #expect(actions.filter { $0.hasPrefix("Copied to the SSD at ") }.count == 1, "\(actions)")
    #expect(!actions.contains { $0.hasPrefix("The copy of archives uses") })
}

@Test func aCopyThatGrowsIsReported() throws {
    #expect(StorageTransfer.growthNote("archives", from: 20_000_000, to: 160_000_000)
        == "The copy of archives uses 160 MB instead of 20 MB, because files that shared space (APFS clones) are separate in a copy")
    #expect(StorageTransfer.growthNote("archives", from: 1_000_000_000, to: 1_100_000_000) == nil)
    #expect(StorageTransfer.growthNote("archives", from: 1_000, to: 9_000_000) == nil)
    let folder = try engineTemporaryDirectory()
    try fill(folder + "/a", megabytes: 5)
    for name in ["b", "c"] { #expect(clonefile(folder + "/a", folder + "/" + name, 0) == 0) }
    #expect((15_000_000..<16_000_000).contains(DiskUsage.bytes(folder)))
    #expect((5_000_000..<6_000_000).contains(DiskUsage.bytes(folder, clonesOnce: true)))
}

/// Real disk images in temporary folders. The agent is never loaded.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func linksSurviveARealRoundTripAndClonesAreReported() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: QuietRunner())
    let folder = config.mountArchivesMount
    defer {
        for mount in Components.mounts(ids: ["archives"], config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    try fill(folder + "/a", megabytes: 60)
    try fm.linkItem(atPath: folder + "/a", toPath: folder + "/link")
    for name in ["c1", "c2"] { #expect(clonefile(folder + "/a", folder + "/" + name, 0) == 0) }
    let install = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                                      components: ComponentRequest(only: ["archives"]), localData: .migrate)
    #expect(install.filter { $0.hasPrefix("The copy of archives uses 180 MB instead of 60 MB") }.count == 1, "\(install)")
    #expect(try inode(folder + "/a") == inode(folder + "/link"))
    let used = try #require(VolumeUse.used(folder))
    #expect((180_000_000..<230_000_000).contains(used), "\(used)")
    _ = try actions.restore(config: config, dryRun: false)
    #expect(try inode(folder + "/a") == inode(folder + "/link"))
    #expect((180_000_000..<182_000_000).contains(DiskUsage.bytes(folder)))
}
