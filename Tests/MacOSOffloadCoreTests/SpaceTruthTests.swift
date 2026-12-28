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
    // A copy makes a separate file of every name, so it needs the space of all of them.
    #expect(try StorageTransfer.measure(folder).bytes >= 20_000_000)
}

@Test func aCopyMakesAFileOfEveryName() throws {
    let source = try engineTemporaryDirectory(), copy = try engineTemporaryDirectory()
    try fill(source + "/a", megabytes: 1)
    try fm.linkItem(atPath: source + "/a", toPath: source + "/b")
    try StorageTransfer.copy(source, to: copy)
    #expect(try inode(copy + "/a") != inode(copy + "/b"))
    #expect(try StorageTransfer.info(copy + "/a")?.st_nlink == 1)
    try StorageTransfer.verify(source, copy)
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
    for id in vms { #expect(Components.note(id)?.contains("For a virtual disk that can be everything in it") == true, "\(id)") }
    for id in ["uv", "bun", "pnpm"] { #expect(Components.note(id)?.contains("--except \(id)") == true, "\(id)") }
    #expect(Components.note("previews") == nil && Components.note("archives") == Components.note("docker"))
    #expect(try world.actions.componentStatuses(config: world.config).first { $0.id == "docker" }?.note == Components.note("docker"))

    func plan(_ ids: [String]) -> [String] {
        world.actions.installPlan(config: world.config, request: ComponentRequest(profile: .yolo, only: ids), policy: .migrate).lines
    }
    for id in vms { #expect(plan([id]).contains { $0.contains("virtual disk") && $0.contains("quit the programs") }, "\(id)") }
    #expect(plan(["pnpm"]).contains { $0.contains("full copies") && $0.contains("--except pnpm") })
    #expect(!plan(["uv", "bun", "archives"]).contains { $0.contains("full copies") })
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
    #expect(try setupLines(world) { $0.add = ["colima"] }.contains { $0.contains("(colima): yours") })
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
    // Nothing on this Mac, nothing to move.
    _ = try world.install()
    #expect(world.attached.contains("device-support") && Set(otherSupport).isDisjoint(with: world.attached), "\(world.attached)")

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
func aRealCopyReportsFilesThatSharedSpace() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: QuietRunner())
    let folder = config.mountArchivesMount
    defer {
        for mount in Components.mounts(ids: ["archives"], config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    try fill(folder + "/a", megabytes: 60)
    for name in ["c1", "c2"] { #expect(clonefile(folder + "/a", folder + "/" + name, 0) == 0) }
    let install = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                                      components: ComponentRequest(only: ["archives"]), localData: .migrate)
    #expect(install.filter { $0.hasPrefix("The copy of archives uses 180 MB instead of 60 MB") }.count == 1, "\(install)")
    let used = try #require(VolumeUse.used(folder))
    #expect((180_000_000..<230_000_000).contains(used), "\(used)")
    _ = try actions.restore(config: config, dryRun: false)
    #expect((180_000_000..<182_000_000).contains(DiskUsage.bytes(folder)))
}

// MARK: - device support that this Mac does not have

private func supportFolder(_ id: String, _ world: ComponentWorld) throws -> String {
    try #require(Components.mounts(ids: [id], config: world.config).first).mountPoint
}

@Test func onlyDeviceSupportOnThisMacIsMovedByDefault() throws {
    for profile in [nil, ComponentTier.standard, .yolo] {
        let world = try ComponentWorld()
        try fill(try supportFolder("device-support-watchos", world) + "/11.0/file", megabytes: 1)
        try fm.createDirectory(atPath: try supportFolder("device-support-tvos", world), withIntermediateDirectories: true)
        _ = try world.install(ComponentRequest(profile: profile), localData: .backupOnly)
        #expect(world.attached.filter(otherSupport.contains) == ["device-support-watchos"], "\(String(describing: profile))")
    }
}

@Test func setupOffersOnlyDeviceSupportOnThisMac() throws {
    let world = try ComponentWorld()
    let empty = try setupLines(world) { ($0.dryRun, $0.yes) = (true, true) }
    #expect(!empty.contains { $0.contains("watchOS") || $0.contains("tvOS") || $0.contains("visionOS") || $0.contains("macOS device") }, "\(empty)")
    // A later run on an existing install.
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let later = try setupLines(world) { ($0.dryRun, $0.yes) = (true, true) }
    #expect(later.contains { $0.hasPrefix("To add them:") } && !later.contains { $0.contains("device-support-") }, "\(later)")
    try fill(try supportFolder("device-support-tvos", world) + "/18.0/file", megabytes: 1)
    let found = try setupLines(world) { ($0.dryRun, $0.yes) = (true, true) }
    #expect(found.contains { $0.hasPrefix("To add them:") && $0.contains("device-support-tvos") && !$0.contains("watchos") }, "\(found)")
}

@Test func deviceSupportByNameAlwaysWorksAndStays() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["device-support-watchos"]))
    #expect(world.attached == ["device-support-watchos"])
    _ = try world.install()
    _ = try world.install(ComponentRequest(profile: .standard))
    #expect(world.attached.filter(otherSupport.contains) == ["device-support-watchos"])

    let other = try ComponentWorld()
    let named = try setupLines(other) { ($0.dryRun, $0.yes, $0.add) = (true, true, ["device-support-macos"]) }
    #expect(named.contains { $0 == "==> Mount macOS device support files" }, "\(named)")
    #expect(!named.contains { $0.contains("watchOS device support") })
}

@Test func componentsSaysWhyDeviceSupportIsNotOffered() throws {
    let world = try ComponentWorld()
    func note(_ id: String) throws -> String? { try world.actions.componentStatuses(config: world.config).first { $0.id == id }?.note }
    for id in otherSupport { #expect(try note(id)?.contains("Not offered") == true && note(id)?.contains("--only \(id)") == true, "\(id)") }
    #expect(try note("device-support") == nil)
    try fill(try supportFolder("device-support-watchos", world) + "/11.0/file", megabytes: 1)
    #expect(try note("device-support-watchos") == nil)
    _ = try world.install(ComponentRequest(only: ["device-support-tvos"]))
    #expect(try note("device-support-tvos") == nil)
}

// MARK: - what only the SSD has

private let onlyCopy = "These files are then only on the SSD:"

@Test func everyPartThatIsYoursHasTheSameNotice() throws {
    let yours = Components.all.filter { $0.data == .yours }.map(\.id)
    #expect(yours.contains("jetbrains") && yours.contains("docker"))
    for id in Components.all.map(\.id) where id != "runtime-image" {
        let world = try ComponentWorld()
        // The folders start empty.
        let lines = world.actions.installPlan(config: world.config, request: ComponentRequest(profile: .yolo, only: [id]), policy: .requireChoice).lines
        #expect(lines.contains(onlyCopy) == yours.contains(id), "\(id): \(lines)")
        guard yours.contains(id) else { continue }
        let note = try #require(Components.component(id).map { $0.dataNote ?? $0.data.note })
        #expect(lines.contains { $0.contains("(\(id)): \(note)") }, "\(id): \(lines)")
        #expect(lines.contains { $0.contains("without macos-offload eject") && $0.contains("last seconds") && $0.contains("being written") }, "\(id)")
    }
}

@Test func theNoticeAlsoComesWithFilesAndInSetup() throws {
    let world = try ComponentWorld()
    try fill(world.config.home + "/Library/Caches/JetBrains/file", megabytes: 60)
    let request = ComponentRequest(profile: .yolo, only: ["jetbrains", "previews"])
    let plan = world.actions.installPlan(config: world.config, request: request, policy: .migrate).lines
    #expect(plan.filter { $0 == onlyCopy }.count == 1 && plan.contains { $0.contains("(jetbrains): yours") }, "\(plan)")
    #expect(!plan.contains { $0.contains("(previews): ") })
    let setup = try setupLines(world) { $0.add = ["jetbrains"] }
    #expect(setup.filter { $0 == onlyCopy }.count == 1, "\(setup)")
    for id in ["jetbrains", "devices", "archives"] { #expect(setup.contains { $0.contains("(\(id)): yours") }, "\(id)") }
    #expect(!setup.contains { $0.contains("(test-devices): ") })
    // What is on the SSD already is not news.
    _ = try world.install(ComponentRequest(only: ["archives"]))
    #expect(!world.actions.installPlan(config: world.config, request: .none, policy: .migrate).lines.contains(onlyCopy))
}

@Test func thePlanNamesFilesWithSeveralNamesOnce() throws {
    let world = try ComponentWorld()
    func link(_ folder: String) throws {
        try fill(folder + "/a", megabytes: 2)
        try fm.linkItem(atPath: folder + "/a", toPath: folder + "/b")
    }
    func count(_ lines: [String]) -> Int { lines.filter { $0.contains("hard links") && $0.contains("separate copies") }.count }
    try fill(world.config.mountArchivesMount + "/a", megabytes: 2)
    let request = ComponentRequest(only: ["archives", "derived-data", "previews"])
    func plan() -> [String] { world.actions.installPlan(config: world.config, request: request, policy: .migrate).lines }
    #expect(count(plan()) == 0)
    #expect(try count(setupLines(world)) == 0)
    try link(world.config.mountDerivedDataMount)
    try link(try supportFolder("previews", world))
    #expect(count(plan()) == 1, "\(plan())")
    #expect(try count(setupLines(world)) == 1)
}

// MARK: - old caches

@Test func aCacheThatStaysHasAReason() throws {
    let elsewhere = try engineTemporaryDirectory()
    try fill(elsewhere + "/pip/file", megabytes: 5)
    for direct in [true, false] {
        let world = try ComponentWorld()
        let caches = world.config.home + "/Library/Caches"
        let link = direct ? caches + "/pip" : caches
        try fm.createDirectory(atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link, withDestinationPath: direct ? elsewhere + "/pip" : elsewhere)
        _ = try world.install(ComponentRequest(only: ["pip", "homebrew"]))
        for dryRun in [true, false] {
            let lines = try world.actions.cleanToolCaches(config: world.config, dryRun: dryRun)
            #expect(lines.count == 1 && lines.first?.contains("pip cache at \(caches)/pip") == true && lines.first?.contains("is a link to") == true, "\(lines)")
        }
        #expect(try setupLines(world).contains { $0.hasPrefix("Keep the pip cache") && $0.contains("is a link to") })
        #expect(fm.fileExists(atPath: elsewhere + "/pip/file"))
    }
    // A cache that cannot be read.
    let world = try ComponentWorld()
    let pip = world.config.home + "/Library/Caches/pip"
    try fill(pip + "/file", megabytes: 5)
    _ = try world.install(ComponentRequest(only: ["pip"]))
    for path in [pip, (pip as NSString).deletingLastPathComponent] {
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let lines = try world.actions.cleanToolCaches(config: world.config, dryRun: false)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        #expect(lines.count == 1 && lines.first?.contains("pip cache") == true && lines.first?.contains("cannot be read") == true, "\(lines)")
    }
    #expect(fm.fileExists(atPath: pip + "/file"))
    // Every Mac has another volume here.
    let caches = OldCaches(config: StorageConfig(root: "/Volumes/SSD", home: "/System/Volumes"))
    #expect(caches.obstacle("/System/Volumes/Preboot") == "it is on another volume" && caches.obstacle("/System/Volumes/missing") == nil)
}

@Test func theUserLearnsThatCachesAreNotCopiedAndHowToKeepThem() throws {
    let world = try ComponentWorld()
    let pip = world.config.home + "/Library/Caches/pip"
    for path in [pip, world.config.home + "/go/pkg/mod"] { try fill(path + "/file", megabytes: 5) }
    func check(_ lines: [String], _ place: Comment) {
        #expect(lines.contains { $0.contains("These files are not copied") && $0.contains("download or build them again") }, place)
        #expect(lines.contains { $0.hasPrefix("To keep a cache that has a command below, do not delete it yet.") }, place)
        #expect(lines.contains { $0.contains("macos-offload tools import pip \(pip.shellQuoted)") }, place)
        #expect(lines.contains { $0.contains("macos-offload tools import go \((world.config.home + "/go/pkg/mod").shellQuoted)") }, place)
    }
    check(try setupLines(world), "setup")
    // An optional one is only deleted when it is chosen.
    try fill(world.config.home + "/.npm/_cacache/file", megabytes: 5)
    let npm = "tools import npm \((world.config.home + "/.npm").shellQuoted)"
    #expect(try !setupLines(world).contains { $0.contains(npm) })
    #expect(try setupLines(world) { $0.add = ["npm"] }.filter { $0.contains(npm) }.count == 1)
    _ = try world.install(ComponentRequest(only: ["pip", "go"]))
    check(try world.actions.cleanToolCaches(config: world.config, dryRun: true), "tools clean --dry-run")
    var shown: [String] = []
    _ = try world.actions.cleanToolCaches(config: world.config, dryRun: false) { shown = $0; return false }
    check(shown, "tools clean")

    // The printed command works, and then it is not printed any more.
    _ = try world.actions.transferTool("pip", action: "import", path: pip, config: world.config, dryRun: false)
    let after = try world.actions.cleanToolCaches(config: world.config, dryRun: true)
    #expect(!after.contains { $0.contains("tools import pip") } && after.contains { $0.hasPrefix("Delete the old pip cache") }, "\(after)")
}

// MARK: - what the images use

@Test func doctorShowsTheEmptyPartOfEachImage() throws {
    let world = try ComponentWorld()
    let image = try #require(Components.mounts(ids: ["previews"], config: world.config).first)
    try fill(world.config.mountArchivesImage + "/bands/0", megabytes: 60)
    try fill(image.imagePath + "/bands/0", megabytes: 8)
    _ = try world.install(ComponentRequest(only: ["archives", "derived-data"]))
    var actions = world.actions
    actions.volumeUse = { _ in 20_000_000 }
    let before = world.runner.commands.count
    let report = Doctor(runner: world.runner, actions: actions).run(config: world.config, requireShims: false, validateSimctl: false)
    let text = try String(decoding: JSONEncoder().encode(report), as: UTF8.self)
    #expect(text.contains(#""emptyBytes":4"#) && text.contains(world.config.mountArchivesImage.replacingOccurrences(of: "/", with: "\\/")), "\(text)")
    // An image that is not mounted is only measured, never attached.
    #expect(text.components(separatedBy: #""emptyBytes""#).count == 2 && text.contains(#""id":"previews""#), "\(text)")
    #expect(!world.runner.commands.dropFirst(before).contains { $0.contains("attach") || $0.contains("hdiutil") })
    #expect(try !String(decoding: JSONEncoder().encode(world.status()), as: UTF8.self).contains("emptyBytes"))
}
