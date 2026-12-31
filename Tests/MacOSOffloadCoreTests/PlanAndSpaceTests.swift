import Foundation
import Testing
@testable import MacOSOffloadCore

private func fill(_ path: String, megabytes: Int) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try Data(repeating: 7, count: megabytes * 1_000_000).write(to: URL(fileURLWithPath: path + "/file"))
}

// MARK: - the plan comes first

@Test func theInstallPlanNamesSizesAndChangesNothing() throws {
    let world = try ComponentWorld()
    let config = world.config
    try fill(config.mountArchivesMount, megabytes: 120)
    let request = ComponentRequest(only: ["archives", "derived-data"])
    let plan = world.actions.installPlan(config: config, request: request, policy: .migrate)
    #expect((120_000_000...121_000_000).contains(plan.bytes))
    #expect(plan.lines.contains { $0.contains("Xcode Archives (archives)") && $0.contains("120 MB") && $0.contains("copy to the SSD") }, "\(plan.lines)")
    #expect(plan.lines.contains { $0.contains("Start empty on the SSD: derived-data") })
    #expect(plan.lines.contains { $0.contains("(archives): yours, cannot be made again") })
    #expect(plan.lines.contains { $0.contains("Keep the SSD connected") })
    #expect(!plan.lines.contains { $0.contains(".sparsebundle") })
    #expect(world.saved() == nil && world.runner.commands.allSatisfy { !$0.contains("attach") })

    let backup = world.actions.installPlan(config: config, request: request, policy: .backupOnly)
    #expect(backup.lines.contains { $0.contains("keep only as a backup on the SSD") })
}

@Test func aRepairWithNothingToCopySaysSo() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let plan = world.actions.installPlan(config: world.config, request: .none, policy: .requireChoice)
    #expect(plan == TransferPlan(lines: ["Plan:", "  Nothing to copy", "  Already set up, only checked: archives"], bytes: 0))
}

@Test func theRestorePlanShowsWhatComesBack() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "go"]))
    var actions = world.actions
    let archives = world.config.mountArchivesMount
    actions.volumeUse = { $0 == archives ? 12_300_000_000 : 1_000_000 }
    let plan = actions.restorePlan(config: world.config, only: nil)
    #expect(plan.bytes == 12_301_000_000)
    #expect(plan.lines.contains { $0.contains("Xcode Archives (archives)") && $0.contains("12.3 GB") && $0.contains("copy to this Mac") })
    #expect(plan.lines.contains { $0.contains("Free on this Mac") })
    let one = actions.restorePlan(config: world.config, only: ["previews"])
    #expect(one.bytes == 1_000_000 && !one.lines.contains { $0.contains("archives") })
}

@Test func everyCopyIsAnnounced() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let steps = LockedBox([String]())
    var actions = world.actions
    actions.onStep = { text in steps.update { $0.append(text) } }
    _ = try actions.restore(config: world.config, dryRun: false, freeBytes: { _ in .max })
    #expect(steps.value.contains("Copy Xcode Archives to this Mac (1 of 2)") && steps.value.contains("Copy SwiftUI preview data to this Mac (2 of 2)"), "\(steps.value)")
}

@Test func aLongStepShowsASignOfLife() throws {
    let lines = LockedBox([String]())
    let reporter = StepReporter(interval: 0.05) { line in lines.update { $0.append(line) } }
    reporter.step("Copy A")
    func signs() -> Int { lines.value.filter { $0.hasPrefix("Still busy: Copy A") }.count }
    let end = Date().addingTimeInterval(20)
    while signs() < 2, Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    reporter.step("Copy B")
    reporter.finish()
    let count = lines.value.count
    #expect(lines.value.first == "Copy A" && lines.value.contains("Copy B"))
    #expect(signs() >= 2, "\(lines.value)")
    Thread.sleep(forTimeInterval: 0.2)
    #expect(lines.value.count == count, "nothing after the end")
}

// MARK: - space

@Test func statusAndDoctorShowWhatTheSSDHolds() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "go"]))
    var actions = world.actions
    let archives = world.config.mountArchivesMount
    actions.volumeUse = { $0 == archives ? 12_300_000_000 : 1_000_000_000 }
    let report = actions.status(config: world.config, scope: .user)
    let space = try #require(report.space)
    #expect(space.components.map(\.id) == ["archives", "previews"] && space.totalBytes == 13_300_000_000)
    #expect(space.macFreeBytes > 0 && space.notCounted == ["go"])
    let lines = MountStatusFormatter.messages(for: report)
    #expect(lines.contains { $0.hasPrefix("On the SSD instead of this Mac: 13.3 GB") && $0.contains("not an exact saving") }, "\(lines)")
    #expect(lines.contains { $0.contains("Xcode Archives (archives)") && $0.contains("12.3 GB") })
    #expect(lines.contains { $0.hasPrefix("Free on this Mac: ") })
    #expect(try String(decoding: JSONEncoder().encode(report), as: UTF8.self).contains(#""totalBytes":13300000000"#))

    // A mount that fails a check is not counted. A plain folder never is.
    let mount = try #require(Components.mounts(ids: ["previews"], config: world.config).first)
    world.state.detach(mount)
    #expect(actions.status(config: world.config, scope: .user).space?.components.map(\.id) == ["archives"])
    #expect(VolumeUse.used(archives) == nil)

    let doctor = Doctor(runner: world.runner).run(config: world.config, requireShims: false, validateSimctl: false)
    #expect((doctor.space?.macFreeBytes ?? 0) > 0)
}

@Test func theVolumeOfAMountPointIsMeasured() throws {
    #expect((VolumeUse.used("/") ?? 0) > 1_000_000_000)
    #expect(VolumeUse.used("/missing") == nil)
}

@Test func theGainIsMeasuredAndNeverNegative() {
    let gb: Int64 = 1_000_000_000
    #expect(StorageSpace.change(before: 10 * gb, after: 61 * gb) == "This Mac now has 61.0 GB free, 51.0 GB more than before.")
    #expect(StorageSpace.change(before: 61 * gb, after: 10 * gb) == "This Mac now has 10.0 GB free, 51.0 GB less than before.")
    #expect(StorageSpace.change(before: 10 * gb, after: 10 * gb + 5) == "This Mac now has 10.0 GB free.")
    let late = StorageSpace.change(before: 10 * gb, after: 11 * gb, moved: 50 * gb)
    #expect(late?.contains("1.0 GB more") == true && late?.contains("snapshot") == true)
    #expect(StorageSpace.change(before: nil, after: gb) == "This Mac now has 1.0 GB free.")
    #expect(StorageSpace.change(before: gb, after: nil) == nil)
}

@Test func aLeftoverCopyShowsItsSize() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    try fill(world.config.mountArchivesMount + ".offload-" + UUID().uuidString, megabytes: 3)
    let check = world.actions.mountChecks(config: world.config, scope: .user, includeLaunchd: false).first { $0.label.hasPrefix("Old local copy") }
    #expect(check?.detail?.contains("(3 MB)") == true, "\(String(describing: check))")
}

/// Real disk images in temporary folders. The agent is never loaded.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func theNumbersAreRightWithRealImages() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    var actions = MountActions(runner: QuietRunner())
    defer {
        for mount in Components.mounts(ids: ["archives", "previews"], config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    try fill(config.mountArchivesMount, megabytes: 150)
    let steps = LockedBox([String]())
    actions.onStep = { text in steps.update { $0.append(text) } }
    let request = ComponentRequest(only: ["archives", "previews"])
    #expect(actions.installPlan(config: config, request: request, policy: .migrate).bytes >= 150_000_000)
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: request, localData: .migrate)
    #expect(steps.value == ["Copy Xcode Archives to the SSD (1 of 1)", "Fill the image of Xcode Archives from that copy (1 of 1)"])

    let space = try #require(actions.status(config: config, scope: .user).space)
    #expect(space.components.map(\.id) == ["archives", "previews"])
    let archives = try #require(space.components.first)
    #expect((150_000_000...400_000_000).contains(archives.bytes), "\(archives)")
    #expect(try #require(space.components.last).bytes < 150_000_000)

    let usage = try #require(actions.status(config: config, scope: .user, detailed: true).usage)
    let image = try #require(usage.images.first)
    #expect(usage.images.map(\.id) == ["archives", "previews"] && usage.images.allSatisfy { $0.isComplete && $0.emptyBytes != nil }, "\(usage)")
    #expect(image.bytes >= 150_000_000 && (150_000_000...160_000_000).contains(usage.backups?.bytes ?? 0), "\(usage)")
    // Deleted files leave empty blocks in the image.
    try FileManager.default.removeItem(atPath: config.mountArchivesMount + "/file")
    try SystemVolumeSyncer().sync(mountPoint: config.mountArchivesMount)
    let empty = actions.status(config: config, scope: .user, detailed: true).usage?.images.first?.emptyBytes ?? 0
    #expect(empty >= (image.emptyBytes ?? 0) + 140_000_000, "\(empty) after \(image)")
    try fill(config.mountArchivesMount, megabytes: 150)

    #expect(actions.restorePlan(config: config, only: ["archives"]).bytes >= 150_000_000)
    _ = try actions.restore(config: config, only: ["archives"], dryRun: false)
    #expect(steps.value.suffix(2) == ["Copy Xcode Archives to this Mac (1 of 1)", "Compare Xcode Archives with its copy (1 of 1)"])
    let later = actions.status(config: config, scope: .user)
    #expect(later.space?.components.map(\.id) == ["previews"])
    #expect(later.components?.first { $0.id == "archives" }?.pinned == true)
    #expect(VolumeUse.used(config.mountArchivesMount) == nil)
    _ = try actions.restore(config: config, dryRun: false)
    #expect(DiskUsage.bytes(config.mountArchivesMount) >= 150_000_000)
}
