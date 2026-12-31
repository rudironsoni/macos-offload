import Darwin
import DiskArbitration
import Foundation
import Testing
@testable import MacOSOffloadCore

/// Images in memory. `hold` runs inside each try and can refuse it.
private struct FakeRelease: ImageReleasing {
    let state: LiveState
    let mounts: [ManagedMount]
    let hold: @Sendable (ManagedMount) throws -> String?

    func plan(_: DiskImageAttachment, device: String, at _: String?, force _: Bool) -> String { device }

    func attempt(_ attachment: DiskImageAttachment, device _: String, at _: String?, force: Bool) throws -> ImageReleaseAttempt {
        #expect(!force)
        let mount = try #require(mounts.first { $0.imagePath == attachment.imagePath })
        if let refusal = try hold(mount) { return ImageReleaseAttempt(refusal: refusal) }
        state.detach(mount)
        return ImageReleaseAttempt(unmounted: true, ejected: true)
    }
}

private struct ReleaseWorld {
    let config: StorageConfig
    let mounts: [ManagedMount]
    let state = LiveState()

    init(_ ids: [String]) throws {
        config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        mounts = Components.mounts(ids: ids, config: config)
        mounts.forEach(state.attach)
    }

    func engine(flusher: MountFlusher? = nil, _ hold: @escaping @Sendable (ManagedMount) throws -> String? = { _ in nil }) -> ManagedRelease {
        ManagedRelease(state: state, releaser: FakeRelease(state: state, mounts: mounts, hold: hold), flusher: flusher)
    }
}

/// Stores that do not depend on each other.
private let independent = ["archives", "previews", "device-support", "derived-data", "devices", "test-devices"]
private let soon = Duration.seconds(5)

@Test func providersAreReleasedAfterEverySimulatorFolder() throws {
    let world = try ReleaseWorld(["xcode-apps", "runtimes", "devices", "test-devices", "archives"])
    let events = LockedBox<[String]>([])
    let engine = world.engine { mount in
        events.update { $0.append("start " + mount.id) }
        // The simulator folders are the slow ones, so a provider would overtake them.
        if mount.isDeviceSet { usleep(100_000) }
        events.update { $0.append("end " + mount.id) }
        return nil
    }
    let outcomes = engine.release(world.mounts, deadline: .now + soon)
    #expect(outcomes.allSatisfy { $0.error == nil })
    #expect(outcomes.map(\.id) == world.mounts.detachOrder.map(\.id))
    let seen = events.value
    let sets = try ["devices", "test-devices"].map { try #require(seen.firstIndex(of: "end " + $0)) }
    let runtimes = try #require(seen.firstIndex(of: "start runtimes"))
    let xcode = try #require(seen.firstIndex(of: "start xcode-apps"))
    #expect(try #require(sets.max()) < runtimes && runtimes < xcode)
    #expect(try world.state.attachments().isEmpty)
}

@Test func atMostEightImagesAreReleasedTogether() throws {
    let world = try ReleaseWorld(Components.all.map(\.id).filter { !["xcode-apps", "runtimes", "runtime-image"].contains($0) })
    try #require(world.mounts.count > 8)
    let running = LockedBox((now: 0, most: 0))
    let engine = world.engine { _ in
        running.update { $0.now += 1; $0.most = max($0.most, $0.now) }
        // Wait until eight run, so that this does not depend on the speed of the Mac.
        let end = Date() + 5
        while running.value.most < 8, Date() < end { usleep(1_000) }
        usleep(20_000)
        running.update { $0.now -= 1 }
        return nil
    }
    #expect(engine.release(world.mounts, deadline: .now + .seconds(30)).allSatisfy { $0.error == nil })
    #expect(running.value.most == 8)
}

@Test func oneDeadlineCountsForAllImages() throws {
    let world = try ReleaseWorld(independent)
    let tried = LockedBox<Set<String>>([])
    var engine = world.engine { mount in
        tried.update { $0.insert(mount.id) }
        return "it is busy"
    }
    engine.width = 2
    let outcomes = engine.release(world.mounts, deadline: .now + .milliseconds(300))
    #expect(outcomes.count == world.mounts.count)
    #expect(outcomes.allSatisfy { $0.error?.exitCode == 75 })
    // The two that ran used up the time. The others are reported, and were never touched.
    #expect(tried.value.count == 2)
    #expect(outcomes.filter { $0.error?.message.contains("out of time") == true }.count == world.mounts.count - 2)
    #expect(try world.state.attachments().count == world.mounts.count)
}

/// Task-local values do not reach the threads of an operation queue.
@Test func releaseWorkersKnowThePowerWindowAndTheLock() throws {
    let world = try ReleaseWorld(independent)
    let awake = LockedBox(true)
    let seen = LockedBox<[Bool]>([])
    let engine = world.engine { mount in
        seen.update { $0.append(MountLifecycleFiles.hasLock && PowerWindow.current != nil) }
        return nil
    }
    let outcomes = PowerWindow.$current.withValue(PowerWindow(deadline: nil) { awake.value }) {
        MountLifecycleFiles.$hasLock.withValue(true) { engine.release(world.mounts, deadline: .now + soon) }
    }
    #expect(seen.value == world.mounts.map { _ in true })
    #expect(outcomes.allSatisfy { $0.error == nil })

    world.mounts.forEach(world.state.attach)
    awake.update { $0 = false }
    seen.update { $0 = [] }
    let asleep = PowerWindow.$current.withValue(PowerWindow(deadline: nil) { awake.value }) {
        engine.release(world.mounts, deadline: .now + soon)
    }
    #expect(seen.value.isEmpty, "a release started after the Mac went to sleep")
    #expect(asleep.count == world.mounts.count)
    #expect(asleep.allSatisfy { $0.error?.message.contains("power transition") == true })
}

@Test func oneFailureIsNamedAndTheOthersAreStillReleased() throws {
    let world = try ReleaseWorld(["archives", "previews", "devices", "runtimes", "xcode-apps"])
    let reported = LockedBox<[String]>([])
    let engine = world.engine { $0.id == "archives" ? "a file is open" : nil }
    let outcomes = engine.release(world.mounts, deadline: .now + .seconds(1)) { outcome in
        reported.update { $0.append(outcome.id) }
    }
    let failed = outcomes.filter { $0.error != nil }
    #expect(failed.map(\.id) == ["archives"])
    #expect(failed.first?.error?.message.contains("a file is open") == true)
    #expect(try world.state.attachments().map(\.imagePath) == [world.config.mountArchivesImage])
    #expect(reported.value.sorted() == outcomes.map(\.id).sorted())
}

/// One at a time, so that the failure is there before the others start.
@Test func aFailureBeforeTheOthersDoesNotStopThem() throws {
    let world = try ReleaseWorld(["archives", "previews", "runtimes", "xcode-apps"])
    let first = try #require(world.mounts.detachOrder.first)
    var engine = world.engine { mount in
        if mount.id == first.id { throw CommandError("cannot read the disk") }
        return nil
    }
    engine.width = 1
    let outcomes = engine.release(world.mounts, deadline: .now + soon)
    #expect(outcomes.filter { $0.error != nil }.map(\.id) == [first.id])
    #expect(try world.state.attachments().map(\.imagePath) == [first.imagePath])
}

/// Simulators read their runtimes and Xcode. Closing those first would cut them off.
@Test func aBusySimulatorFolderKeepsItsProviders() throws {
    let world = try ReleaseWorld(["archives", "devices", "runtimes", "xcode-apps"])
    let engine = world.engine { $0.id == "devices" ? "it is busy" : nil }
    let outcomes = engine.release(world.mounts, deadline: .now + .milliseconds(200))
    #expect(outcomes.filter { $0.error == nil }.map(\.id) == ["archives"])
    for id in ["runtimes", "xcode-apps"] {
        #expect(outcomes.first { $0.id == id }?.error?.message.contains("simulator") == true)
        #expect(world.state.isMounted(at: try #require(world.mounts.first { $0.id == id }).mountPoint))
    }
}

/// A crash between the unmount and the eject leaves this behind, and the SSD cannot be ejected.
@Test func anImageThatIsAttachedButNotMountedIsReleased() throws {
    let world = try ReleaseWorld(["archives", "previews"])
    let archives = try #require(world.mounts.first { $0.id == "archives" })
    world.state.keepOnlyTheImage(archives)
    #expect(world.engine().release(world.mounts, deadline: .now + soon).allSatisfy { $0.error == nil })
    #expect(try world.state.attachments().isEmpty)

    // The same for a single image, as uninstall and restore release it.
    let component = try ComponentWorld()
    _ = try component.install(ComponentRequest(only: ["archives"]))
    let mount = try #require(Components.mounts(ids: ["archives"], config: component.config).first)
    component.state.keepOnlyTheImage(mount)
    _ = try component.actions.unmount(managedMount: mount, dryRun: false)
    #expect(try component.state.attachments().isEmpty)
}

@Test func anImageOfAnotherToolIsNeverReleased() throws {
    let world = try ReleaseWorld(["archives"])
    let mount = try #require(world.mounts.first)
    for (path, shown) in [("/elsewhere.sparsebundle", mount.mountPoint), (mount.imagePath, "/Volumes/Repair")] {
        let state = FakeMountState(
            mounts: [MountEntry(device: "/dev/disk9s1", mountPoint: shown, fileSystem: "apfs", ownersIgnored: false)],
            attachments: [DiskImageAttachment(imagePath: path, devices: ["/dev/disk9"], mountPoints: [shown])])
        let releaser = FakeRelease(state: world.state, mounts: world.mounts) { _ in Issue.record("touched \(path)"); return nil }
        let outcomes = ManagedRelease(state: state, releaser: releaser).release([mount], deadline: .now + soon)
        #expect(outcomes.first?.error != nil)
    }
}

/// Everything that is mounted is written first, and a flush that fails keeps its image.
@Test func imagesAreFlushedBeforeTheyAreReleased() throws {
    let world = try ReleaseWorld(["archives", "previews", "runtime-image"])
    let path = Dictionary(uniqueKeysWithValues: world.mounts.map { ($0.id, $0.mountPoint) })
    let syncer = RecordingSyncer(failing: [try #require(path["previews"])])
    let engine = world.engine(flusher: MountFlusher(state: world.state, syncer: syncer)) { mount in
        #expect(mount.readOnlyRuntime || syncer.synced.contains(mount.mountPoint))
        return nil
    }
    let outcomes = engine.release(world.mounts, deadline: .now + soon)
    #expect(outcomes.filter { $0.error != nil }.map(\.id) == ["previews"])
    #expect(Set(syncer.synced) == Set([path["archives"], path["previews"]].compactMap { $0 }))
}

/// macOS refuses to eject a disk while this process has it open for a flush.
@Test func aFlushThatHangsIsCounted() throws {
    final class Stuck: VolumeSyncing, @unchecked Sendable {
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        func sync(mountPoint _: String) throws { started.signal(); finish.wait() }
    }
    let syncer = Stuck()
    let counter = FlushesInProgress()
    let flusher = MountFlusher(state: FakeMountState(), syncer: syncer, inProgress: counter)
    #expect(counter.count == 0)
    let group = DispatchGroup()
    for _ in 0..<2 {
        group.enter()
        Thread.detachNewThread { _ = flusher.sync("/nowhere"); group.leave() }
        syncer.started.wait()
    }
    #expect(counter.count == 2)
    syncer.finish.signal()
    syncer.finish.signal()
    group.wait()
    #expect(counter.count == 0)
}

/// The answers of Disk Arbitration arrive on this queue, so nothing may wait on it.
@Test func theApprovalQueueNeverRunsARelease() throws {
    let world = try ReleaseWorld(["archives"])
    let engine = world.engine { _ in Issue.record("released on the approval queue"); return nil }
    let outcomes = DiskApproval.queue.sync { engine.release(world.mounts, deadline: .now + soon) }
    #expect(outcomes.first?.error?.message.contains("approval") == true)
    #expect(world.engine().release(world.mounts, deadline: .now + soon).first?.error == nil)
}

// MARK: - a busy image, for each command

/// macOS refuses the first two tries of an eject and allows the third.
@Test(arguments: ["restore", "uninstall", "compact", "sleep"])
func aBusyImageStopsNoCommand(_ command: String) throws {
    let refusals = LockedBox<[String]>([])
    let world = try ComponentWorld { _, arguments in
        guard arguments.first == "eject", let refusal = refusals.value.first else { return nil }
        refusals.update { $0.removeFirst() }
        return ProcessResult(exitCode: 1, stdout: "", stderr: refusal)
    }
    world.ejectPatience = MountActions().ejectPatience
    let config = world.config
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    try world.giveImagesASize()
    refusals.update { $0 = ["Resource busy", "Volume failed to eject"] }
    switch command {
    case "restore": _ = try world.actions.restore(config: config, dryRun: false, freeBytes: { _ in .max })
    case "uninstall": _ = try world.actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    case "compact": _ = try world.actions.compact(config: config, only: nil, dryRun: false, detach: true)
    default: try AgentLifecycle(config: config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer())).sleep()
    }
    #expect(refusals.value.isEmpty)
    #expect(world.attached == (command == "compact" ? ["archives", "previews"] : []))
    if command == "sleep" { #expect(world.snapshot()?.lastSleep?.summary == "images detached, backing volume flushed") }
}

/// One busy image used up the whole time before sleep. The others stayed attached, and nothing was reported.
@Test func aBusyImageLeavesTimeForTheOthersBeforeSleep() throws {
    let world = try ComponentWorld()
    world.ejectPatience = MountActions().ejectPatience
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "device-support"]))
    let first = try #require(Components.mounts(ids: ["archives", "previews", "device-support"], config: world.config).detachOrder.first)
    world.failEject = [first.id]
    let syncer = RecordingSyncer()
    let agent = AgentLifecycle(config: world.config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: syncer))
    try agent.sleep(deadline: .now + .seconds(3))
    #expect(world.attached == [first.id])
    #expect(world.snapshot()?.lastSleep?.summary == "partial, backing volume flushed")
    #expect(syncer.synced.last == world.config.root)
}

/// Each close and each flush takes a moment here, as on a real disk.
private struct SlowSyncer: VolumeSyncing {
    let recorded = RecordingSyncer()
    func sync(mountPoint: String) throws { usleep(100_000); try recorded.sync(mountPoint: mountPoint) }
}

/// Half of the remaining time for each busy image left nothing for the idle ones after them.
@Test func severalBusyImagesLeaveTimeForTheOthersBeforeSleep() throws {
    let world = try ComponentWorld { _, arguments in
        if arguments.first == "eject" { usleep(300_000) }
        return nil
    }
    world.ejectPatience = MountActions().ejectPatience
    let ids = independent + ["device-support-watchos"]
    _ = try world.install(ComponentRequest(only: ids))
    let order = Components.mounts(ids: ids, config: world.config).detachOrder.map(\.id)
    try #require(order.count == 7)
    world.failEject = Set(order.prefix(4))
    let syncer = SlowSyncer()
    try AgentLifecycle(config: world.config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: syncer)).sleep()
    #expect(Set(world.attached) == Set(order.prefix(4)))
    #expect(world.snapshot()?.lastSleep?.summary == "partial, backing volume flushed")
    #expect(syncer.recorded.synced.filter { $0 == world.config.root }.count == 2 && syncer.recorded.synced.last == world.config.root)
}

/// When even one try for each image takes too long, the last flush still has its time.
@Test func theLastFlushBeforeSleepHasItsOwnTime() throws {
    let world = try ComponentWorld { _, arguments in
        if arguments.first == "eject" { usleep(4_000_000) }
        return nil
    }
    world.ejectPatience = MountActions().ejectPatience
    let ids = Components.all.map(\.id).filter { !["xcode-apps", "runtimes", "runtime-image"].contains($0) }
    _ = try world.install(ComponentRequest(profile: .yolo, only: ids))
    // More than eight seconds of tries, with eight at a time.
    try #require(world.attached.count > 20)
    world.failEject = Set(world.attached)
    let syncer = RecordingSyncer()
    let agent = AgentLifecycle(config: world.config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: syncer))
    try agent.sleep(deadline: .now + .seconds(10))
    let sleep = try #require(world.snapshot()?.lastSleep)
    #expect(sleep.summary == "partial, backing volume flushed")
    #expect(sleep.components.values.contains { $0.contains("no time left") })
    #expect(syncer.synced.last == world.config.root && syncer.synced.filter { $0 == world.config.root }.count == 2)
}

// MARK: - real images

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
struct RealReleaseTests {
    private let config: StorageConfig
    private let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    private let mounts: [ManagedMount]

    init() throws {
        config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
        let ids = Array(Components.all.map(\.id).filter { !["xcode-apps", "runtimes", "runtime-image"].contains($0) }.prefix(8))
        mounts = Array(Components.mounts(ids: ids, config: config).prefix(8))
        _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                                components: ComponentRequest(only: Array(Set(mounts.map(\.id)))))
    }

    private func attached() throws -> [DiskImageAttachment] { try actions.state.attachments().attachments(under: config.root) }

    private func detachAll() {
        for mount in Components.mounts(ids: mounts.map(\.id), config: config) { _ = try? actions.unmount(managedMount: mount, dryRun: false) }
    }

    @Test func eightImagesAreReleasedAndABusyOneStays() throws {
        defer { detachAll() }
        try #require(try attached().count >= 8)
        let busy = mounts[3]
        let open = try #require(fopen(busy.mountPoint + "/open", "w"))
        let first = actions.release.release(mounts, deadline: .now + .seconds(3))
        #expect(first.filter { $0.error != nil }.map(\.id) == [busy.id])
        #expect(first.first { $0.id == busy.id }?.error?.exitCode == 75)
        #expect(try actions.state.attachments().contains(imagePath: busy.imagePath, mountedAt: busy.mountPoint))
        fputs("still writable", open)
        fclose(open)
        let start = ContinuousClock.now
        #expect(actions.release.release(mounts, deadline: .now + .seconds(30)).allSatisfy { $0.error == nil })
        print("release of the last image:", ContinuousClock.now - start)
        let left = Set(try attached().map(\.imagePath)).intersection(mounts.map(\.imagePath))
        #expect(left.isEmpty)
    }

    /// Disk Arbitration asks every program that listens and waits for each. The release must not.
    @Test func aProgramThatNeverAnswersDoesNotDelayARelease() throws {
        defer { detachAll() }
        let busy = mounts[0]
        let listener = SilentListener()
        let session = try #require(DASessionCreate(nil))
        let device = try #require(try actions.state.mounts().entry(at: busy.mountPoint)?.device)
        let name = (device as NSString).lastPathComponent as CFString
        DARegisterDiskUnmountApprovalCallback(session, [kDADiskDescriptionMediaBSDNameKey: name] as CFDictionary, { _, context in
            Unmanaged<SilentListener>.fromOpaque(context!).takeUnretainedValue().ask()
            return nil
        }, Unmanaged.passUnretained(listener).toOpaque())
        DASessionSetDispatchQueue(session, listener.queue)
        defer {
            listener.answer.signal()
            DASessionSetDispatchQueue(session, nil)
            listener.queue.sync {}
        }
        // The proof that the listener is there: diskutil waits for it.
        let result = try? SystemCommandRunner().run("/usr/sbin/diskutil", arguments: ["unmount", busy.mountPoint], environment: [:], timeoutSeconds: 3)
        try #require(listener.asked.wait(timeout: .now()) == .success && result?.succeeded != true)

        let start = ContinuousClock.now
        #expect(actions.release.release(mounts, deadline: .now + .seconds(8)).allSatisfy { $0.error == nil })
        // Through Disk Arbitration it took 9.9 seconds.
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(Set(try attached().map(\.imagePath)).intersection(mounts.map(\.imagePath)).isEmpty)
    }

    /// The state after a kill between the unmount and the eject.
    @Test func imagesThatACrashLeftAttachedAreMountedAgainOrReleased() throws {
        defer { detachAll() }
        for mount in mounts.prefix(3) { try #require(HeldImageRelease.unmount(mount.mountPoint, 0) == 0) }
        _ = try actions.reconcile(config: config, dryRun: false)
        #expect(try actions.verifiedMountedIDs(mounts: mounts).count == mounts.count)

        for mount in mounts.prefix(3) { try #require(HeldImageRelease.unmount(mount.mountPoint, 0) == 0) }
        #expect(actions.release.release(mounts, deadline: .now + .seconds(30)).allSatisfy { $0.error == nil })
        #expect(Set(try attached().map(\.imagePath)).intersection(mounts.map(\.imagePath)).isEmpty)
    }
}

private final class SilentListener: @unchecked Sendable {
    let queue = DispatchQueue(label: "silent-listener")
    let asked = DispatchSemaphore(value: 0)
    let answer = DispatchSemaphore(value: 0)

    func ask() {
        asked.signal()
        _ = answer.wait(timeout: .now() + 60)
    }
}
