import Darwin
import DiskArbitration
import Foundation
import Testing
@testable import MacOSOffloadCore

/// An SSD that goes away while its images are in use, and comes back.
private final class LossWorld {
    let world: ComponentWorld
    /// What fsck_apfs answers.
    let check = LockedBox(ProcessResult(exitCode: 0, stdout: "", stderr: ""))
    /// Each attach and eject is an event for the agent.
    let onDisk = LockedBox<@Sendable () -> Void>({})
    let duringCheck = LockedBox<@Sendable () -> Void>({})
    var config: StorageConfig { world.config }

    init(_ components: [String] = ["archives", "previews"]) throws {
        let (check, onDisk, duringCheck) = (self.check, onDisk, duringCheck)
        world = try ComponentWorld { executable, arguments in
            if executable == "/usr/sbin/diskutil", arguments.contains("attach") || arguments.first == "eject" { onDisk.value() }
            guard executable == "/sbin/fsck_apfs" else { return nil }
            duringCheck.value()
            return check.value
        }
        _ = try world.install(ComponentRequest(only: components))
    }

    var checks: [String] { world.runner.commands.filter { $0.hasPrefix("/sbin/fsck_apfs ") } }
    var alerts: [String] { world.runner.commands.filter { $0.hasPrefix("/usr/bin/osascript ") } }

    /// `vanishes`: macOS takes the dead mounts away before we do.
    func lose(vanishes: Bool = false) throws {
        let mounts = try ManagedMounts.installed(config: config)
        try FileManager.default.moveItem(atPath: config.root, toPath: config.root + ".away")
        let probe = LosingProbe { [world] in if vanishes { world.detachAll() } }
        let actions = MountActions(runner: world.runner, state: world.state, probe: probe)
        #expect(throws: CommandError.self) { try actions.reconcile(config: config, dryRun: false) }
        #expect(world.attached.isEmpty)
        try #require(!mounts.isEmpty)
    }

    func comeBack() throws { try FileManager.default.moveItem(atPath: config.root + ".away", toPath: config.root) }

    func reconcile(dryRun: Bool = false) throws -> [String] { try world.actions.reconcile(config: config, dryRun: dryRun) }

    func agent() -> AgentLifecycle {
        AgentLifecycle(config: config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    }
}

private struct LosingProbe: MountProbing {
    let whenAsked: @Sendable () -> Void
    func isDead(mountPoint: String) -> Bool {
        whenAsked()
        return true
    }
}

@Test(arguments: [false, true]) func afterALossOnlyFilesThatCannotBeMadeAgainAreChecked(vanishes: Bool) throws {
    let loss = try LossWorld()
    try loss.lose(vanishes: vanishes)
    try loss.comeBack()

    _ = try loss.reconcile()

    #expect(loss.checks.count == 1)
    #expect(loss.checks.first?.hasPrefix("/sbin/fsck_apfs -n /dev/rdisk") == true)
    let commands = loss.world.runner.commands
    let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
    let checked = try #require(commands.firstIndex { $0.hasPrefix("/sbin/fsck_apfs") })
    #expect(commands[checked - 1] == "/usr/bin/hdiutil attach -nomount \(archives.imagePath)")
    // Ejected again before it is mounted at its place.
    let next = commands[(checked + 1)...].first { $0.contains(" eject ") || $0.contains(" --mountPoint ") }
    #expect(next?.contains(" eject ") == true)
    #expect(loss.world.attached == ["archives", "previews"])
    #expect(loss.world.snapshot()?.state == .ready)

    // It passed, so the next connection is as fast as before.
    for mount in try ManagedMounts.installed(config: loss.config) { _ = try loss.world.actions.unmount(managedMount: mount, dryRun: false) }
    _ = try loss.reconcile()
    #expect(loss.checks.count == 1)
}

/// macOS took the mount away before anybody looked, perhaps only for a moment. No dead mount shows that.
@Test(arguments: ["gone", "back at once", "only the image is left"])
func theAgentRemembersWhatWasMounted(_ how: String) throws {
    let loss = try LossWorld()
    let agent = loss.agent()
    try agent.reconcile()
    loss.world.detachAll()
    if how != "back at once" {
        if how == "only the image is left" {
            let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
            loss.world.state.attach(archives)
            loss.world.state.keepOnlyTheImage(archives)
        }
        try FileManager.default.moveItem(atPath: loss.config.root, toPath: loss.config.root + ".away")
        #expect(throws: CommandError.self) { try agent.reconcile() }
        #expect(throws: CommandError.self) { try agent.reconcile() }
        try loss.comeBack()
    }
    try agent.reconcile()
    #expect(loss.checks.count == 1)
    #expect(loss.world.attached == ["archives", "previews"])

    // Once is enough.
    try agent.reconcile()
    #expect(loss.checks.count == 1)
}

/// The image itself says that nobody closed it. That does not depend on which process saw the loss.
@Test(arguments: ["restart", "sleep", "after a clean eject"]) func anImageThatNobodyClosedIsChecked(_ how: String) throws {
    let loss = try LossWorld()
    let agent = loss.agent()
    try agent.reconcile()
    switch how {
    case "restart":
        // The agent dies together with the mount, and the next one only finds the SSD.
        loss.world.detachAll()
        try loss.agent().reconcile()
    case "sleep":
        // The SSD was away for a moment, and the sleep comes before anybody looked.
        loss.world.detachAll()
        try agent.sleep()
        try agent.wake()
    default:
        for mount in try ManagedMounts.installed(config: loss.config) { _ = try loss.world.actions.unmount(managedMount: mount, dryRun: false) }
        try agent.reconcile()
    }
    #expect(loss.checks.count == (how == "after a clean eject" ? 0 : 1))
    #expect(loss.world.attached == ["archives", "previews"])
}

/// The SSD goes away, and the Mac sleeps before anybody looked. Then it restarts before the SSD is back.
@Test func aLossBeforeASleepIsRememberedOverARestartOfTheMac() throws {
    let loss = try LossWorld()
    let agent = loss.agent()
    try agent.reconcile()
    loss.world.detachAll()
    try FileManager.default.moveItem(atPath: loss.config.root, toPath: loss.config.root + ".away")
    #expect(throws: CommandError.self) { try agent.sleep() }
    #expect(throws: CommandError.self) { try agent.wake() }
    try loss.comeBack()
    try loss.agent().reconcile()
    #expect(loss.checks.count == 1)
}

/// An image that cannot carry the mark is remembered in the home folder instead.
@Test func anImageThatCannotBeMarkedIsCheckedToo() throws {
    let loss = try LossWorld()
    let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
    _ = try loss.world.actions.unmount(managedMount: archives, dryRun: false)
    chmod(archives.imagePath, 0o500)
    defer { chmod(archives.imagePath, 0o700) }
    _ = try loss.reconcile()
    try #require(loss.checks.isEmpty && loss.world.attached == ["archives", "previews"])
    loss.world.detachAll()
    _ = try loss.reconcile()
    #expect(loss.checks.count == 1)
}

/// No answer is no proof that the image was closed.
@Test func aMarkThatCannotBeReadCounts() throws {
    let image = try engineTemporaryDirectory()
    #expect(!InUseMark.isLeft(on: image))
    #expect(!InUseMark.isLeft(on: image + "/missing"))
    chmod(image, 0o300)
    defer { chmod(image, 0o700) }
    #expect(InUseMark.isLeft(on: image))
}

/// An eject or a sleep stops the command, or it runs out of time. macOS can finish the attach all the
/// same, and then the image is in use without anybody knowing. A clear refusal leaves nothing behind.
@Test(arguments: ["stopped", "out of time", "hdiutil out of time", "refused"]) func anAttachThatCanEndLateKeepsTheMark(_ how: String) throws {
    let isValid = LockedBox(true)
    let isFailing = LockedBox(false)
    let checks = LockedBox(0)
    let world = try ComponentWorld { executable, arguments in
        if executable == "/sbin/fsck_apfs" { checks.update { $0 += 1 } }
        // Without this command, as on macOS 15, hdiutil attaches from the start.
        if how.hasPrefix("hdiutil"), isFailing.value, executable == "/usr/sbin/diskutil", arguments.contains("--help") {
            return ProcessResult(exitCode: 1, stdout: "", stderr: "no")
        }
        guard isFailing.value, arguments.contains("attach"), arguments.contains(where: { $0.hasSuffix("Archives.sparsebundle") }) else { return nil }
        if how == "stopped" { isValid.update { $0 = false } }
        let isHung = how == "out of time" ? executable == "/usr/sbin/diskutil" : how == "hdiutil out of time"
        return ProcessResult(exitCode: isHung ? 124 : 1, stdout: "", stderr: "no")
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let archives = Components.mounts(ids: ["archives"], config: world.config)[0]
    _ = try world.actions.unmount(managedMount: archives, dryRun: false)
    #expect(!InUseMark.isLeft(on: archives.imagePath))
    isFailing.update { $0 = true }
    #expect(throws: CommandError.self) {
        try PowerWindow.$current.withValue(PowerWindow(deadline: nil) { isValid.value }) { try world.actions.reconcile(config: world.config, dryRun: false) }
    }
    #expect(InUseMark.isLeft(on: archives.imagePath) == (how != "refused"))
    isFailing.update { $0 = false }
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    #expect(checks.value == (how == "refused" ? 0 : 1))
}

/// The same when the mark is in the home folder, because the image takes none. A check that is still
/// owed from before stays.
@Test(arguments: [false, true]) func aRefusedAttachLeavesNoCheckBehind(isOwed: Bool) throws {
    let isFailing = LockedBox(false)
    let checks = LockedBox(0)
    let world = try ComponentWorld { executable, arguments in
        if executable == "/sbin/fsck_apfs" {
            checks.update { $0 += 1 }
            return ProcessResult(exitCode: 65, stdout: "", stderr: "busy")
        }
        guard isFailing.value, arguments.contains("--mountPoint"), arguments.last?.hasSuffix("Archives.sparsebundle") == true else { return nil }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "no")
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let archives = Components.mounts(ids: ["archives"], config: world.config)[0]
    _ = try world.actions.unmount(managedMount: archives, dryRun: false)
    if isOwed { world.actions.markForCheck([archives], config: world.config) }
    chmod(archives.imagePath, 0o500)
    defer { chmod(archives.imagePath, 0o700) }
    isFailing.update { $0 = true }
    let agent = AgentLifecycle(config: world.config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    func tryTwice() {
        for _ in 1...2 {
            #expect(throws: CommandError.self) { try agent.reconcile() }
            #expect(world.snapshot()?.unchecked == (isOwed ? ["archives"] : nil))
        }
    }
    // Each check attaches and ejects the image, which wakes the agent. A second one would go on for ever.
    tryTwice()
    #expect(checks.value == (isOwed ? 1 : 0))
    // The next connection asks again, and so does the user.
    try world.actions.writeLifecycleSnapshot(
        snapshot: MountLifecycleSnapshot(state: .waitingForVolume, rootPath: world.config.root, volumeUUID: nil, mountedIDs: []), config: world.config)
    tryTwice()
    #expect(checks.value == (isOwed ? 2 : 0))
    #expect(throws: CommandError.self) { try world.actions.reconcile(config: world.config, dryRun: false) }
    tryTwice()
    #expect(checks.value == (isOwed ? 3 : 0))
}

/// No answer about the mark is a reason to check, and no reason to believe that it is there.
@Test func anImageWhoseMarkCannotBeReadIsRememberedInTheHomeFolder() throws {
    let loss = try LossWorld()
    let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
    _ = try loss.world.actions.unmount(managedMount: archives, dryRun: false)
    chmod(archives.imagePath, 0o300)
    defer { chmod(archives.imagePath, 0o700) }
    try #require(InUseMark.isLeft(on: archives.imagePath))
    loss.world.actions.markInUse(archives, config: loss.config)
    #expect(loss.world.snapshot()?.unchecked == ["archives"])
}

/// The list in the home folder can be missing at the moment when it is the only place left.
@Test func theFallbackOfTheMarkWorksWithoutASnapshot() throws {
    let loss = try LossWorld()
    let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
    _ = try loss.world.actions.unmount(managedMount: archives, dryRun: false)
    chmod(archives.imagePath, 0o500)
    defer { chmod(archives.imagePath, 0o700) }
    try FileManager.default.removeItem(atPath: loss.config.mountStatePath)
    loss.world.actions.markInUse(archives, config: loss.config)
    #expect(loss.world.snapshot()?.unchecked == ["archives"])
    #expect(loss.world.snapshot()?.state != .ready)
}

/// The report of a sleep must not say that we closed an image that went away by itself.
@Test func sleepSaysWhichImageWentAwayByItself() throws {
    let loss = try LossWorld()
    let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
    try loss.agent().reconcile()
    let syncer = VanishingSyncer(point: archives.mountPoint) { [state = loss.world.state] in state.detach(archives) }
    let agent = AgentLifecycle(config: loss.config, actions: loss.world.actions,
                               flusher: MountFlusher(state: loss.world.state, syncer: syncer), grace: 0)
    try agent.sleep()
    let sleep = loss.world.snapshot()?.lastSleep
    #expect(sleep?.components["archives"]?.contains("went away") == true, "\(sleep?.components ?? [:])")
    #expect(sleep?.components["previews"] == "flushed and detached")
    #expect(sleep?.summary.hasPrefix("partial") == true)
}

private struct VanishingSyncer: VolumeSyncing {
    let point: String
    let vanish: @Sendable () -> Void
    func sync(mountPoint: String) throws { if PathMatching.same(mountPoint, point) { vanish() } }
}

/// Only an unmount that worked, and then an eject that worked, is a clean close.
@Test(arguments: ["closed", "closed, seen late", "attached again", "attached again, unmounted", "attached again, ejected",
                  "attached again and gone at once", "gone by itself", "unmounted, then gone", "gone, and the rest was ejected"])
func onlyACleanCloseTakesTheMarkAway(_ how: String) throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let mount = Components.mounts(ids: ["archives"], config: world.config)[0]
    let answers: [ImageReleaseAttempt] = switch how {
    case "closed": [ImageReleaseAttempt(refusal: "busy", unmounted: true), ImageReleaseAttempt(ejected: true)]
    case "closed, seen late", "attached again", "attached again and gone at once": [ImageReleaseAttempt(unmounted: true, ejected: true)]
    case "attached again, unmounted": [ImageReleaseAttempt(unmounted: true, ejected: true), ImageReleaseAttempt(unmounted: true)]
    case "attached again, ejected": [ImageReleaseAttempt(unmounted: true, ejected: true), ImageReleaseAttempt(ejected: true)]
    case "gone by itself": [ImageReleaseAttempt()]
    case "unmounted, then gone": [ImageReleaseAttempt(refusal: "busy", unmounted: true), ImageReleaseAttempt()]
    default: [ImageReleaseAttempt(refusal: "busy"), ImageReleaseAttempt(ejected: true)]
    }
    let state = world.state
    let isGoneAfterALook = LockedBox(false)
    let releaser = ScriptedRelease(mount: mount, state: state, answers: LockedBox(answers)) {
        guard how == "closed, seen late" || how.hasPrefix("attached again") else { return false }
        // macOS still lists the image for a moment, or it is mounted anew.
        state.detach(mount)
        state.attach(mount)
        if how == "closed, seen late" { state.keepOnlyTheImage(mount) }
        isGoneAfterALook.update { $0 = how == "closed, seen late" || how.hasSuffix("at once") }
        return true
    }
    let seen = SeenOnce(state: state, isOver: isGoneAfterALook) { state.detach(mount) }
    let isClosed = try ManagedRelease(state: seen, releaser: releaser).release(mount, deadline: .now + .seconds(2))
    #expect(try state.attachments().isEmpty)
    let isExpected = ["closed", "closed, seen late"].contains(how)
    #expect(isClosed == isExpected)
    #expect(InUseMark.isLeft(on: mount.imagePath) == !isExpected)
}

/// The image goes away right after somebody looked, once `isOver` is set.
private struct SeenOnce: MountStateReading {
    let state: LiveState
    let isOver: LockedBox<Bool>
    let vanish: @Sendable () -> Void

    func mounts() throws -> [MountEntry] { try state.mounts() }
    func attachments() throws -> [DiskImageAttachment] {
        defer { if isOver.value { isOver.update { $0 = false }; vanish() } }
        return try state.attachments()
    }
}

/// A refusal leaves the image attached without its mount. `isStill` runs after the first answer. When it is
/// true, the image is still or again there, and goes away in the next try at the latest.
private struct ScriptedRelease: ImageReleasing {
    let mount: ManagedMount
    let state: LiveState
    let answers: LockedBox<[ImageReleaseAttempt]>
    let isStill: @Sendable () -> Bool
    let isFirst = LockedBox(true)

    func plan(_: DiskImageAttachment, device _: String, at _: String?, force _: Bool) -> String { "" }
    func attempt(_: DiskImageAttachment, device _: String, at _: String?, force _: Bool) throws -> ImageReleaseAttempt {
        guard let answer = answers.value.first else {
            state.detach(mount)
            return ImageReleaseAttempt()
        }
        answers.update { $0.removeFirst() }
        defer { isFirst.update { $0 = false } }
        if isFirst.value, isStill() { return answer }
        if answer.refusal == nil { state.detach(mount) } else { state.keepOnlyTheImage(mount) }
        return answer
    }
}

/// Nobody closed the images when the Mac crashed or lost power. A normal shutdown looks the same.
@Test func anImageFromBeforeARestartOfTheMacIsChecked() throws {
    let loss = try LossWorld()
    let image = Components.mounts(ids: ["archives"], config: loss.config)[0].imagePath
    loss.world.detachAll()
    // The mark of another start of the Mac, or of another Mac.
    let value = "another start"
    try #require(setxattr(image, "io.github.rudironsoni.macos-offload.in-use", value, value.utf8.count, 0, XATTR_NOFOLLOW) == 0)
    // The agent of the new start knows nothing about the old one.
    try? FileManager.default.removeItem(atPath: loss.config.mountStatePath)
    try loss.agent().reconcile()
    #expect(loss.checks.count == 1)
    #expect(loss.world.attached == ["archives", "previews"])
    try loss.agent().reconcile()
    #expect(loss.checks.count == 1)
}

/// After a sleep the images are attached again. That is no loss.
@Test func theImagesThatTheAgentEjectsForSleepAreNotChecked() throws {
    let loss = try LossWorld()
    let agent = loss.agent()
    try agent.reconcile()
    try agent.sleep()
    #expect(loss.world.attached.isEmpty)
    try agent.wake()
    #expect(loss.world.attached == ["archives", "previews"])
    #expect(loss.checks.isEmpty)
}

/// Without the saved list nobody mounts or ejects anything, and what is mounted is still saved.
@Test func everyMountedImageIsSavedWithoutTheSavedList() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    #expect(!Components.classicIDs.contains("previews"))
    try FileManager.default.removeItem(atPath: world.config.mountConfigurationPath)
    let saved = try MountFlusher(state: world.state, syncer: RecordingSyncer()).flush(config: world.config)
    let points = Components.mounts(ids: ["archives", "previews"], config: world.config).map(\.mountPoint)
    #expect(saved.map(\.path).sorted() == (points + [world.config.root]).sorted())
}

/// The snapshot can be unreadable by then. The check itself knows that it got no answer.
@Test func aCheckWithoutAnAnswerStopsACompactAlsoWithoutTheSnapshot() throws {
    let loss = try LossWorld()
    try loss.world.giveImagesASize()
    loss.world.detachAll()
    let file = loss.config.mountStatePath
    loss.check.update { $0 = ProcessResult(exitCode: 124, stdout: "", stderr: "") }
    loss.duringCheck.update { $0 = { try? FileManager.default.removeItem(atPath: file) } }
    #expect(throws: CommandError.self) {
        try loss.world.actions.compact(config: loss.config, only: ["archives"], dryRun: false, detach: true)
    }
    #expect(!loss.world.runner.commands.contains { $0.contains(" resize ") })
}

@Test func aCleanEjectIsNotFollowedByACheck() throws {
    let loss = try LossWorld()
    let volume = try ManagedMounts.installed(config: loss.config)
    for mount in volume { _ = try loss.world.actions.unmount(managedMount: mount, dryRun: false) }
    try FileManager.default.moveItem(atPath: loss.config.root, toPath: loss.config.root + ".away")
    #expect(throws: CommandError.self) { try loss.reconcile() }
    try loss.comeBack()
    _ = try loss.reconcile()
    #expect(loss.checks.isEmpty)
    #expect(loss.world.attached == ["archives", "previews"])
}

@Test func aDamagedImageStaysAwayAndIsNamedWhileTheOthersAreMounted() throws {
    let loss = try LossWorld()
    try loss.lose()
    try loss.comeBack()
    loss.check.update { $0 = ProcessResult(exitCode: 8, stdout: "", stderr: "error: btn") }

    let agent = loss.agent()
    let error = #expect(throws: CommandError.self) { try agent.reconcile() }

    let image = Components.mounts(ids: ["archives"], config: loss.config)[0].imagePath
    #expect(error?.exitCode == 78)
    #expect(error?.message.contains("archives stays locked") == true)
    #expect(error?.message.contains(image) == true)
    #expect(error?.message.contains("First Aid") == true)
    #expect(loss.world.attached == ["previews"])
    #expect(loss.world.snapshot()?.failures?.keys.sorted() == ["archives"])
    #expect(try enginePermissions(loss.config.mountArchivesMount) == 0o555)
    #expect(loss.alerts.count { $0.contains("archives stays locked") } == 1)

    // It is asked every time until the check passes.
    #expect(throws: CommandError.self) { try loss.reconcile() }
    #expect(loss.world.attached == ["previews"])
    loss.check.update { $0 = ProcessResult(exitCode: 0, stdout: "", stderr: "") }
    _ = try loss.reconcile()
    #expect(loss.world.attached == ["archives", "previews"])
    #expect(loss.checks.count == 3)
}

/// The check itself attaches and ejects the image, and both wake the agent again.
@Test func theAgentAsksOnlyOnceAboutADamagedImage() throws {
    let loss = try LossWorld()
    try loss.lose()
    try loss.comeBack()
    loss.check.update { $0 = ProcessResult(exitCode: 8, stdout: "", stderr: "error: btn") }
    let context = MountAgentContext(actions: loss.world.actions, config: loss.config, effectiveRoot: EffectiveRootCache(),
                                    flusher: MountFlusher(state: loss.world.state, syncer: RecordingSyncer()), settleDelay: 0)
    loss.onDisk.update { $0 = { [weak context] in context?.trigger() } }
    context.trigger()
    waitFor("the others") { loss.world.attached == ["previews"] }
    usleep(1_000_000)
    context.queue.sync {}
    #expect(loss.checks.count == 1)
    #expect(loss.world.snapshot()?.failures?["archives"]?.contains("First Aid") == true)
    #expect(loss.alerts.count { $0.contains("archives stays locked") } == 1)

    // The user opens it in Disk Utility, as the message says. Nobody takes it away.
    let archives = Components.mounts(ids: ["archives"], config: loss.config)[0]
    loss.world.state.attach(archives)
    loss.world.state.keepOnlyTheImage(archives)
    context.trigger()
    context.queue.sync {}
    #expect(throws: CommandError.self) { try loss.world.actions.reconcileInstalled(config: loss.config) }
    #expect(try loss.world.state.attachments().attachments(of: archives.imagePath).count == 1)
    #expect(loss.checks.count == 1)
    loss.world.state.detach(archives)

    // Repair asks again, and so does the next connection of the SSD.
    #expect(throws: CommandError.self) { try loss.world.install() }
    #expect(loss.checks.count == 2)
    // The agent sees the loss itself.
    try FileManager.default.moveItem(atPath: loss.config.root, toPath: loss.config.root + ".away")
    context.trigger()
    context.queue.sync {}
    #expect(loss.world.snapshot()?.state == .waitingForVolume)
    try loss.comeBack()
    context.trigger()
    context.queue.sync {}
    #expect(loss.checks.count == 3)
    loss.check.update { $0 = ProcessResult(exitCode: 0, stdout: "", stderr: "") }
    _ = try loss.world.install()
    #expect(loss.world.attached == ["archives", "previews"])
    context.trigger()
    context.queue.sync {}
    #expect(loss.checks.count == 4 && loss.world.snapshot()?.state == .ready)
}

/// The Mac goes to sleep, or the user ejects the SSD. The image was attached only for the check.
@Test(arguments: ["attach", "check"]) func aCheckThatIsCutOffLeavesNothingAttached(_ moment: String) throws {
    let loss = try LossWorld()
    try loss.lose()
    try loss.comeBack()
    let isValid = LockedBox(true)
    let end: @Sendable () -> Void = { isValid.update { $0 = false } }
    if moment == "check" { loss.duringCheck.update { $0 = end } } else { loss.onDisk.update { $0 = end } }
    loss.check.update { $0 = ProcessResult(exitCode: 124, stdout: "", stderr: "") }
    let error = #expect(throws: CommandError.self) {
        try PowerWindow.$current.withValue(PowerWindow(deadline: nil) { isValid.value }) { _ = try loss.agent().reconcile() }
    }
    #expect(error?.message.contains("power transition") == true)
    #expect(try loss.world.state.attachments().isEmpty)
    #expect(loss.world.snapshot()?.unchecked == ["archives"] && loss.world.snapshot()?.damaged == nil)

    // After the wake it is checked again.
    isValid.update { $0 = true }
    loss.duringCheck.update { $0 = {} }
    loss.onDisk.update { $0 = {} }
    loss.check.update { $0 = ProcessResult(exitCode: 0, stdout: "", stderr: "") }
    try loss.agent().reconcile()
    #expect(loss.world.attached == ["archives", "previews"])
}

/// No answer proves no damage. Files that are fine must not stay away because of it.
/// 124: too long. 137: killed. 65 and 66: seen when the disk was in use and when it could not be opened.
@Test(arguments: [124, 137, 65, 66] as [Int32]) func aCheckWithoutAnAnswerDoesNotKeepTheFilesAway(code: Int32) throws {
    let loss = try LossWorld(["archives"])
    try loss.lose()
    try loss.comeBack()
    loss.check.update { $0 = ProcessResult(exitCode: code, stdout: "", stderr: "") }
    let actions = try loss.reconcile()
    #expect(actions.contains { $0.contains("Warning: archives was not checked for damage") })
    #expect(loss.world.attached == ["archives"])

    // The next connection tries again.
    loss.world.detachAll()
    _ = try loss.reconcile()
    #expect(loss.checks.count == 2)
}

@Test func aDryRunOnlySaysThatItWouldCheck() throws {
    let loss = try LossWorld()
    try loss.lose()
    try loss.comeBack()
    let before = loss.world.runner.commands.count { $0.contains("attach") }
    let plan = try loss.reconcile(dryRun: true)
    #expect(plan.count { $0.hasPrefix("check ") } == 1)
    #expect(loss.checks.isEmpty && loss.world.attached.isEmpty)
    #expect(loss.world.runner.commands.count { $0.contains("attach") } == before)
    _ = try loss.reconcile()
    #expect(loss.checks.count == 1)
}

/// The cable was out for a moment: the image is there again, and its old mount is dead.
@Test func aQuickReconnectIsCheckedToo() throws {
    let loss = try LossWorld()
    let dead = Set(try ManagedMounts.installed(config: loss.config).map(\.mountPoint))
    let actions = MountActions(runner: loss.world.runner, state: loss.world.state, probe: StaticMountProbe(dead: dead))
    _ = try? actions.reconcile(config: loss.config, dryRun: false)
    #expect(loss.checks.count == 1)
}

/// Whatever stops us in the middle of the release, the mark is already on the disk.
@Test func theMarkIsSyncedBeforeTheDeadMountIsTakenAway() throws {
    let synced = LockedBox<[String]>([])
    let atEject = LockedBox<[(marks: [String]?, synced: Bool)]>([])
    let current = LockedBox<ComponentWorld?>(nil)
    let world = try ComponentWorld { _, arguments in
        guard let world = current.value, arguments.first == "eject" else { return nil }
        atEject.update { $0.append((world.snapshot()?.unchecked, synced.value.contains { $0.contains("/macos-offload/") && $0.contains(".new-") })) }
        return nil
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let point = world.config.mountArchivesMount
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".away")
    let actions = MountActions(runner: world.runner, state: world.state, probe: StaticMountProbe(dead: [point]))
    current.update { $0 = world }
    MountLifecycleFiles.$sync.withValue({ file in
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(file, F_GETPATH, &path) == 0 { synced.update { $0.append(String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)) } }
        return fsync(file)
    }, operation: {
        _ = try? actions.releaseOrphanedAttachments(config: world.config, dryRun: false)
    })
    #expect(atEject.value.count == 1)
    #expect(atEject.value.first?.marks == ["archives"])
    #expect(atEject.value.first?.synced == true)
}

@Test func compactDoesNotChangeAnImageThatIsDamaged() throws {
    let loss = try LossWorld()
    try loss.world.giveImagesASize()
    try loss.lose()
    try loss.comeBack()
    loss.check.update { $0 = ProcessResult(exitCode: 8, stdout: "", stderr: "") }
    let error = #expect(throws: CommandError.self) {
        try loss.world.actions.compact(config: loss.config, only: ["archives"], dryRun: false)
    }
    #expect(error?.message.contains("archives stays locked") == true)
    #expect(!loss.world.runner.commands.contains { $0.contains(" resize ") || $0.contains(" compact ") })
}

/// Runs only what works on disks. No notifications, and nothing for launchd.
private struct DiskOnlyRunner: CommandRunning {
    let checks = LockedBox(0)
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        try run(executable, arguments: arguments, environment: environment, timeoutSeconds: 300)
    }
    func run(_ executable: String, arguments: [String], environment: [String: String], timeoutSeconds: TimeInterval) throws -> ProcessResult {
        if executable == "/sbin/fsck_apfs" { checks.update { $0 += 1 } }
        guard ["/usr/sbin/diskutil", "/usr/bin/hdiutil", "/sbin/fsck_apfs", "/sbin/newfs_apfs", "/sbin/mount"].contains(executable) else {
            return ProcessResult(exitCode: executable == "/bin/launchctl" ? 113 : 0, stdout: "", stderr: "")
        }
        return try SystemCommandRunner().run(executable, arguments: arguments, environment: environment, timeoutSeconds: timeoutSeconds)
    }
}

/// The agent with the real events of macOS and a real image that is damaged. Temporary folders only.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func theEventsOfARealCheckDoNotStartItAgain() throws {
    let runner = DiskOnlyRunner()
    let c = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions(runner: runner, reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mounts = Components.mounts(ids: ["archives", "previews"], config: c)
    let archives = mounts[0]
    defer {
        for mount in mounts {
            for attached in (try? actions.state.attachments().attachments(of: mount.imagePath)) ?? [] {
                _ = try? actions.eject(attached, force: false, dryRun: false)
            }
        }
    }
    _ = try actions.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: mounts.map(\.id)))
    actions.markForCheck([archives], config: c)
    for mount in mounts { _ = try actions.unmount(managedMount: mount, dryRun: false, unlock: false) }
    // Everything after the first block.
    let band = try FileHandle(forUpdating: URL(fileURLWithPath: archives.imagePath + "/bands/0"))
    let size = try band.seekToEnd()
    try band.seek(toOffset: 4_096)
    try band.write(contentsOf: Data(repeating: 0xA5, count: Int(min(size, 8_000_000)) - 4_096))
    try band.close()

    let context = MountAgentContext(actions: actions, config: c, effectiveRoot: EffectiveRootCache(), flusher: MountFlusher())
    let session = try #require(DASessionCreate(kCFAllocatorDefault))
    let opaque = Unmanaged.passUnretained(context).toOpaque()
    let changed: DADiskAppearedCallback = { _, context in
        context.map { Unmanaged<MountAgentContext>.fromOpaque($0).takeUnretainedValue().trigger() }
    }
    DARegisterDiskAppearedCallback(session, nil, changed, opaque)
    DARegisterDiskDisappearedCallback(session, nil, changed, opaque)
    let events = DispatchQueue(label: "events")
    DASessionSetDispatchQueue(session, events)
    defer {
        DASessionSetDispatchQueue(session, nil)
        events.sync {}
        context.queue.sync {}
    }
    waitFor("the other image") { (try? actions.verifiedMountedIDs(mounts: [mounts[1]])) != nil }
    Thread.sleep(forTimeInterval: 5)
    #expect(runner.checks.value == 1)

    // As Disk Utility has it during First Aid.
    try #require(SystemCommandRunner().run("/usr/bin/hdiutil", arguments: ["attach", "-nomount", archives.imagePath], environment: [:]).succeeded)
    Thread.sleep(forTimeInterval: 3)
    #expect(try actions.state.attachments().attachments(of: archives.imagePath).count == 1)
    #expect(runner.checks.value == 1)
    #expect(MountLifecycleFiles.loadSnapshot(config: c, fileManager: .default)?.failures?["archives"]?.contains("First Aid") == true)
}

/// macOS closes the images here, and not a fake. The SSD is a disk image of its own, so it can be pulled.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aRealEjectTakesTheMarkAwayAndARealPullLeavesIt() throws {
    let tool = SystemCommandRunner()
    func hdiutil(_ arguments: String...) throws {
        let result = try tool.run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "\(arguments.joined(separator: " ")): \(result.stderr)")
    }
    let (folder, disk) = (try engineTemporaryDirectory(), try engineTemporaryDirectory() + "/disk.sparseimage")
    let c = StorageConfig(root: folder + "/offload", home: try engineTemporaryDirectory())
    let actions = MountActions()
    let installer = MountActions(runner: DiskOnlyRunner(), reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let archives = Components.mounts(ids: ["archives"], config: c)[0]
    func connect() throws { try hdiutil("attach", "-quiet", "-nobrowse", "-owners", "on", "-mountpoint", folder, disk) }
    func isConnected() -> Bool { (try? actions.state.mounts().entry(at: folder)) != nil }
    try hdiutil("create", "-quiet", "-size", "2g", "-type", "SPARSE", "-fs", "APFS", "-volname", "Marks", disk)
    try connect()
    defer {
        _ = try? actions.unmount(managedMount: archives, dryRun: false, unlock: false)
        for attached in (try? actions.state.attachments().attachments(of: archives.imagePath)) ?? [] {
            _ = try? actions.eject(attached, force: true, dryRun: false)
        }
        if isConnected() { try? hdiutil("detach", "-quiet", "-force", folder) }
    }
    try FileManager.default.createDirectory(atPath: c.root, withIntermediateDirectories: true)
    _ = try installer.install(config: c, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: ["archives"]))
    #expect(InUseMark.isLeft(on: archives.imagePath))
    _ = try actions.unmount(managedMount: archives, dryRun: false, unlock: false)
    #expect(!InUseMark.isLeft(on: archives.imagePath))

    #expect(try !actions.reconcile(config: c, dryRun: false).contains { $0.contains("for damage") })
    try "kept".write(toFile: archives.mountPoint + "/marker", atomically: true, encoding: .utf8)
    _ = try MountFlusher().flush(config: c)
    // macOS can answer "busy" although the disk is gone.
    _ = try tool.run("/usr/bin/hdiutil", arguments: ["detach", "-quiet", "-force", folder], environment: [:])
    waitFor("the pull") { !isConnected() }
    #expect(throws: CommandError.self) { try actions.reconcile(config: c, dryRun: false) }
    try connect()
    #expect(InUseMark.isLeft(on: archives.imagePath))
    // Nobody but the image remembers it now.
    try FileManager.default.removeItem(atPath: c.mountStatePath)
    let lines = try actions.reconcile(config: c, dryRun: false)
    #expect(lines.filter { $0.contains("for damage") }.count == 1, "\(lines)")
    #expect(try !actions.reconcile(config: c, dryRun: false).contains { $0.contains("for damage") })
    #expect(try String(contentsOfFile: archives.mountPoint + "/marker", encoding: .utf8) == "kept")
}
