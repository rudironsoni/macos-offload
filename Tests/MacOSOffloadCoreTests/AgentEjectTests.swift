import Foundation
import Testing
@testable import MacOSOffloadCore

/// An SSD, the agent, and somebody who wants to eject. `disk987s1` is the SSD.
private final class Desk: @unchecked Sendable {
    let seen = LockedBox(Seen())
    let world: ComponentWorld
    let syncer = SlowSyncer()
    let present = LockedBox(true)
    let ejects = LockedBox<[String]>([])
    let refusal = LockedBox<String?>(nil)
    /// Runs inside our own eject.
    let duringEject = LockedBox<@Sendable () -> Void>({})
    let isConnected = LockedBox(true)
    let exits = LockedBox<[Int32]>([])
    private(set) var context: MountAgentContext!

    /// The folders of `dead` are left over from a connection that is gone.
    init(_ components: [String] = ["archives", "previews"], dead: [String] = [], limits: EjectLimits = Desk.limits) throws {
        world = try ejectWorld(seen, components: components)
        world.probe = StaticMountProbe(dead: Set(Components.mounts(ids: dead, config: world.config).map(\.mountPoint)))
        var hooks = EjectHooks()
        let (present, ejects, refusal, exits, root) = (present, ejects, refusal, exits, world.config.root)
        let (duringEject, isConnected) = (duringEject, isConnected)
        hooks.volume = { _ in present.value ? ("disk987s1", root) : ("disk3s5", "/System/Volumes/Data") }
        hooks.eject = { device in
            ejects.update { $0.append(device) }
            duringEject.value()
            if refusal.value == nil { present.update { $0 = false } }
            return refusal.value
        }
        hooks.physicalDisk = { _ in isConnected.value ? "disk986" : nil }
        hooks.exit = { code in exits.update { $0.append(code) } }
        let flusher = MountFlusher(state: world.state, syncer: syncer, inProgress: FlushesInProgress())
        context = MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(), flusher: flusher,
                                    settleDelay: 0.05, limits: limits, hooks: hooks)
        attachments = LockedBox(0)
        let attachments = attachments
        world.onAttach = { attachments.update { $0 += 1 } }
    }

    static let limits = EjectLimits(answer: 3, lock: 0.5, look: 5, settle: 0, finish: 20, hold: 30, stop: 10)

    /// Images that were attached since the start.
    let attachments: LockedBox<Int>
    var alerts: [String] { world.runner.commands.filter { $0.hasPrefix("/usr/bin/osascript ") } }

    /// As macOS asks: on the approval queue.
    func ask(_ device: String = "/dev/disk987s1") -> (text: String?, seconds: TimeInterval) {
        let start = Date()
        let text = DiskApproval.queue.sync { context.mayUnmount(device: device) }
        return (text, Date().timeIntervalSince(start))
    }
}

private final class SlowSyncer: VolumeSyncing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    let isBlocked = LockedBox(false)
    /// Folders that cannot be saved.
    let broken = LockedBox<[String]>([])

    var paths: [String] { lock.withLock { recorded } }
    func forget() { lock.withLock { recorded = [] } }

    func sync(mountPoint: String) throws {
        while isBlocked.value { usleep(10_000) }
        if broken.value.contains(mountPoint) { throw CommandError("cannot flush \(mountPoint): Input/output error", exitCode: 74) }
        lock.withLock { recorded.append(mountPoint) }
    }
}

// `ask` uses the approval queue, which is one for the process.
@Suite(.serialized) struct AgentEjectTests {
    @Test func aPlainEjectClosesTheImagesAndThenAgrees() throws {
        let desk = try Desk()
        #expect(desk.ask().text == nil)
        #expect(desk.world.attached.isEmpty)
        #expect(desk.world.snapshot()?.state == .waitingForVolume)
        #expect(desk.syncer.paths.contains(desk.world.config.root))
        // Its images leave one by one, and each is an event.
        desk.context.trigger()
        #expect((try? MountLifecycleFiles.withLock(config: desk.world.config, fileManager: .default, timeoutSeconds: 0) {}) == nil)
        desk.present.update { $0 = false }
        desk.context.send(.pathLost(device: "disk987s1"))
        try MountLifecycleFiles.withLock(config: desk.world.config, fileManager: .default, timeoutSeconds: 10) {}
        #expect(desk.ejects.value.isEmpty, "the agent ejects nothing that macOS ejects")
    }

    /// After a quick unplug and replug some folders are still from the old connection for a few seconds.
    @Test func aFolderOfAConnectionThatIsGoneIsNoReasonToRefuse() throws {
        let desk = try Desk(dead: ["archives"])
        let folder = desk.world.config.mountArchivesMount
        desk.syncer.broken.update { $0 = [folder] }
        #expect(desk.ask().text == nil)
        #expect(desk.world.attached.isEmpty)
        #expect(desk.world.runner.commands.filter { $0.contains("eject force") }.count == 1, "only the dead one is forced")
        #expect(desk.world.snapshot()?.unchecked == ["archives"], "it was not closed, so the next mount checks it")
        desk.present.update { $0 = false }
        desk.context.send(.pathLost(device: "disk987s1"))
        waitFor("a word about the loss", 10) { desk.alerts.contains { $0.contains("The last changes in archives may be lost") } }
    }

    @Test func aFolderThatWorksButCannotBeSavedIsAReasonToRefuse() throws {
        let desk = try Desk(dead: ["previews"])
        let mounts = Components.mounts(ids: ["archives", "previews"], config: desk.world.config).map(\.mountPoint)
        desk.syncer.broken.update { $0 = mounts }
        let text = desk.ask().text
        #expect(text?.contains("cannot be saved") == true && text?.contains(desk.world.config.mountArchivesMount) == true)
        #expect(desk.world.attached.contains("archives"))
        #expect(!desk.world.runner.commands.contains { $0.contains("eject force") })
    }

    @Test func macOSGetsAMomentAfterTheLastImageLeft() throws {
        var limits = Desk.limits
        limits.settle = 0.6
        let desk = try Desk(limits: limits)
        let answer = desk.ask()
        #expect(answer.text == nil && answer.seconds >= 0.6)
        #expect(EjectLimits().settle == 0.5)
    }

    @Test func outOfTimeGoesOnClosingAndEjectsItselfOnce() throws {
        var limits = Desk.limits
        limits.answer = 1
        let desk = try Desk(limits: limits)
        desk.syncer.isBlocked.update { $0 = true }
        let answer = desk.ask()
        #expect(answer.text == EjectText.saving)
        #expect(answer.seconds < 2.5)
        #expect(desk.ejects.value.isEmpty)
        desk.syncer.isBlocked.update { $0 = false }
        waitFor("our own eject") { !desk.alerts.isEmpty }
        desk.context.send(.pathLost(device: "disk987s1"))
        #expect(desk.world.attached.isEmpty)
        #expect(desk.attachments.value == 0)
        #expect(desk.ejects.value == ["disk987s1"])
        #expect(desk.alerts.count == 1)
        #expect(desk.alerts.first?.contains("You can unplug \((desk.world.config.root as NSString).lastPathComponent) now.") == true)
    }

    @Test func aSecondRequestWaitsForTheSameWork() throws {
        var limits = Desk.limits
        limits.answer = 1
        let desk = try Desk(limits: limits)
        desk.syncer.isBlocked.update { $0 = true }
        #expect(desk.ask().text == EjectText.saving)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { desk.syncer.isBlocked.update { $0 = false } }
        #expect(desk.ask().text == nil)
        #expect(desk.world.attached.isEmpty)
        #expect(desk.ejects.value.isEmpty, "macOS does it now")
    }

    @Test func aProgramInTheWayIsNamedAndNothingIsClosed() throws {
        let desk = try Desk()
        let root = desk.world.config.root
        desk.seen.update {
            $0.processes = [(60, "/Applications/Editor.app/Contents/MacOS/Editor")]
            $0.files = [(60, ["7 0x1 \(root)/notes"])]
        }
        let text = desk.ask().text
        #expect(text?.contains("quit it: Editor (PID 60)") == true)
        #expect(text?.contains("Nothing was closed") == true)
        #expect(desk.world.attached == ["archives", "previews"])
        waitFor("a notification") { !desk.alerts.isEmpty }
        #expect(desk.alerts.count == 1 && desk.alerts.first?.contains("Editor (PID 60)") == true)
        #expect(desk.ejects.value.isEmpty)
        #expect(!desk.world.changes.contains { $0.contains("kill") })
    }

    /// macOS ignores a refusal when the unmount is forced, but it waits for the answer.
    @Test func aProgramInTheWayIsNamedOnlyAfterEverythingIsSaved() throws {
        let desk = try Desk()
        let root = desk.world.config.root
        desk.seen.update { $0.processes = [(60, "/opt/editor")]; $0.files = [(60, ["7 0x1 \(root)/notes"])] }
        desk.syncer.isBlocked.update { $0 = true }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { desk.syncer.isBlocked.update { $0 = false } }
        let answer = desk.ask()
        let saved = Set(desk.syncer.paths)
        #expect(answer.text?.contains("editor (PID 60)") == true)
        #expect(answer.seconds >= 0.6)
        let mounts = try ManagedMounts.installed(config: desk.world.config).map(\.mountPoint)
        #expect(saved == Set(mounts + [root]))
    }

    /// The agent must not promise an eject when it knows who is in the way.
    @Test func aProgramIsNamedInTimeAlsoWhenTheFlushIsSlow() throws {
        var limits = Desk.limits
        limits.answer = 1
        let desk = try Desk(limits: limits)
        desk.seen.update { $0.processes = [(60, "/opt/editor")]; $0.files = [(60, ["7 0x1 \(desk.world.config.root)/notes"])] }
        desk.syncer.isBlocked.update { $0 = true }
        let answer = desk.ask()
        #expect(answer.text?.contains("editor (PID 60)") == true)
        #expect((0.9...2.5).contains(answer.seconds))
        desk.syncer.isBlocked.update { $0 = false }
        waitFor("usable again") { desk.context.awakeWindow() != nil }
        waitFor("a notification") { !desk.alerts.isEmpty }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(desk.alerts.count == 1)
        #expect(desk.world.attached == ["archives", "previews"])
        #expect(desk.ejects.value.isEmpty)
    }

    @Test func aFlushThatNeverEndsDoesNotKeepTheLock() throws {
        var limits = Desk.limits
        limits.answer = 0.5
        limits.finish = 1
        let desk = try Desk(limits: limits)
        desk.seen.update { $0.processes = [(60, "/opt/editor")]; $0.files = [(60, ["7 0x1 \(desk.world.config.root)/notes"])] }
        desk.syncer.isBlocked.update { $0 = true }
        #expect(desk.ask().text?.contains("editor (PID 60)") == true)
        waitFor("usable again", 5) { desk.context.awakeWindow() != nil }
        desk.syncer.isBlocked.update { $0 = false }
    }

    @Test func aBusyImageBringsTheOthersBack() throws {
        var limits = Desk.limits
        limits.finish = 1
        limits.answer = 10
        let desk = try Desk(["archives", "previews", "derived-data"], limits: limits)
        let before = desk.world.attached
        desk.world.failEject = ["archives"]
        #expect(desk.ask().text?.contains("A system process keeps it in use") == true)
        waitFor("everything mounted") { desk.world.attached == before }
        #expect(desk.attachments.value == 2)
        waitFor("a notification") { desk.alerts.count == 1 }
        #expect(desk.ejects.value.isEmpty)
    }

    @Test func noAnswerIsGivenWhileAFlushRuns() throws {
        var limits = Desk.limits
        limits.answer = 0.5
        let desk = try Desk(limits: limits)
        desk.syncer.isBlocked.update { $0 = true }
        for _ in 0..<3 { #expect(desk.ask().text != nil) }
        desk.syncer.isBlocked.update { $0 = false }
        waitFor("closed") { !desk.ejects.value.isEmpty }
    }

    @Test func sleepLeavesADiskAloneThatIsBeingEjected() throws {
        let desk = try Desk()
        #expect(desk.ask().text == nil)
        desk.syncer.forget()
        let allowed = LockedBox(0)
        desk.context.powerEvent(0xe0000280, token: 1) { allowed.update { $0 += 1 } }
        #expect(allowed.value == 1, "sleep waits for nothing")
        Thread.sleep(forTimeInterval: 0.3)
        #expect(desk.syncer.paths.isEmpty)
        // The hold ends in sleep, and nothing is mounted before the Mac is awake again.
        desk.context.send(.holdEnded(1))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(desk.attachments.value == 0)
        desk.context.powerEvent(0xe0000300) {}
        waitFor("mounted after wake") { desk.world.attached == ["archives", "previews"] }
    }

    @Test func anEjectOfTheCommandNeverWaitsForTheWorker() throws {
        let desk = try Desk()
        desk.world.detachAll()
        // `macos-offload eject` holds the lock, and the images that left started a reconcile.
        let command = try OtherHolder(desk.world.config)
        desk.context.trigger()
        Thread.sleep(forTimeInterval: 0.3)
        let answer = desk.ask()
        #expect(answer.text == nil)
        #expect(answer.seconds < 1)
        command.release()
        Thread.sleep(forTimeInterval: 0.5)
        #expect(desk.attachments.value == 0, "macOS still ejects")
    }

    /// The command ejects next to the agent, is refused, and mounts everything again.
    private func afterAFailedCommand(_ desk: Desk) throws -> [ManagedMount] {
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        let command = try OtherHolder(desk.world.config)
        desk.world.detachAll()
        #expect(desk.ask().text == nil)
        mounts.forEach(desk.world.state.attach)
        command.release()
        desk.syncer.forget()
        return mounts
    }

    @Test func aPlainEjectWorksRightAfterAFailedCommand() throws {
        let desk = try Desk()
        let mounts = try afterAFailedCommand(desk)
        #expect(desk.ask().text == nil)
        #expect(desk.world.attached.isEmpty)
        #expect(Set(desk.syncer.paths).isSuperset(of: mounts.map(\.mountPoint)))
        #expect(desk.attachments.value == 0)
    }

    /// Each image that comes back is an event.
    @Test func theFlushGoesOnRightAfterAFailedCommand() throws {
        let desk = try Desk()
        let mounts = try afterAFailedCommand(desk)
        #expect(desk.context.awakeWindow() == nil)
        desk.context.trigger()
        waitFor("the flush may run", 5) { desk.context.awakeWindow() != nil }
        #expect(desk.world.attached == mounts.map(\.id))
        #expect(desk.alerts.isEmpty)
    }

    /// An agent or a command that ended in the middle leaves images that are attached and not mounted.
    @Test func anImageWithoutAMountIsClosedToo() throws {
        let desk = try Desk()
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        mounts.forEach(desk.world.state.keepOnlyTheImage)
        #expect(desk.ask().text == nil)
        #expect(try desk.world.state.attachments().isEmpty)
    }

    /// The request stops a mount in the middle, and macOS attaches the image all the same, after the
    /// others were closed. Seen with the real agent. When that never ends, the disk is not free.
    @Test(arguments: [1, .max])
    func anImageThatComesLateIsClosedToo(times: Int) throws {
        var limits = Desk.limits
        (limits.settle, limits.finish) = (0.3, 1)
        let desk = try Desk(limits: limits)
        let state = desk.world.state
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        state.detach(mounts[0])
        let isOver = LockedBox(false)
        defer { isOver.update { $0 = true } }
        DispatchQueue.global().async {
            var left = times
            while !isOver.value, left > 0 {
                if (try? state.attachments().isEmpty) == true { state.attach(mounts[0]); left -= 1 }
                usleep(10_000)
            }
        }
        let text = desk.ask().text
        #expect(times == 1 ? text == nil : text?.contains("attached again") == true)
        if times == 1 { #expect(try state.attachments().isEmpty) }
    }

    /// The same when nothing else was attached.
    @Test func anImageThatComesLateIsClosedAlsoWhenItIsTheOnlyOne() throws {
        var limits = Desk.limits
        limits.settle = 0.5
        let desk = try Desk(limits: limits)
        let state = desk.world.state
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        desk.world.detachAll()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { state.attach(mounts[0]) }
        #expect(desk.ask().text == nil)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(try state.attachments().isEmpty)
        #expect(desk.world.snapshot()?.state == .waitingForVolume)
    }

    /// The same while another process has the lock. One that only looks is waited for. One that works can
    /// be our own eject, which cannot be waited for, but the late image is still seen.
    @Test(arguments: [true, false]) func anImageThatComesLateIsSeenBehindTheLockOfAnother(isShared: Bool) throws {
        var limits = Desk.limits
        limits.settle = 0.5
        let desk = try Desk(limits: limits)
        let state = desk.world.state
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        desk.world.detachAll()
        let other = try OtherHolder(desk.world.config, shared: isShared)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            state.attach(mounts[0])
            if isShared { other.release() }
        }
        #expect(desk.ask().text == (isShared ? nil : EjectText.working))
        Thread.sleep(forTimeInterval: 0.4)
        #expect(try state.attachments().isEmpty == isShared)
        other.release()
    }

    /// Somebody opened the image that came late. They are named, and it is not closed under them.
    @Test func aProgramInAnImageThatCameLateIsNamed() throws {
        var limits = Desk.limits
        limits.settle = 0.5
        let desk = try Desk(limits: limits)
        let (state, seen) = (desk.world.state, desk.seen)
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        state.detach(mounts[0])
        DispatchQueue.global().async {
            let end = Date().addingTimeInterval(10)
            while (try? state.attachments().isEmpty) != true, Date() < end { usleep(10_000) }
            seen.update {
                $0.processes = [(60, "/Applications/Editor.app/Contents/MacOS/Editor")]
                $0.files = [(60, ["7 0x1 \(mounts[0].mountPoint)/notes"])]
            }
            state.attach(mounts[0])
        }
        let text = desk.ask().text
        #expect(text?.contains("quit it: Editor (PID 60)") == true)
        #expect(text?.contains("Nothing was closed") == false)
        #expect(desk.world.runner.commands.contains { $0.contains("lsof") && $0.contains(mounts[0].mountPoint) })
        #expect(state.isMounted(at: mounts[0].mountPoint))
    }

    @Test func aShortCheckOfAnotherProcessRefusesNothing() throws {
        let desk = try Desk()
        let tool = try OtherHolder(desk.world.config, shared: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { tool.release() }
        #expect(desk.ask().text == nil)
        #expect(desk.world.attached.isEmpty)
    }

    @Test func aLongOperationRefusesAfterEverythingIsSaved() throws {
        var limits = Desk.limits
        limits.lock = 2
        limits.answer = 7.5
        let desk = try Desk(limits: limits)
        let install = try OtherHolder(desk.world.config)
        let answer = desk.ask()
        #expect(answer.text == EjectText.working)
        #expect((1.9...4).contains(answer.seconds))
        let mounts = try ManagedMounts.installed(config: desk.world.config)
        #expect(Set(desk.syncer.paths).isSuperset(of: mounts.map(\.mountPoint)))
        #expect(desk.world.attached == mounts.map(\.id))
        install.release()
    }

    @Test func aCopyOfTheDiskChangesNothing() throws {
        let desk = try Desk()
        #expect(desk.ask("/dev/disk555s1").text == nil)
        #expect(desk.world.attached == ["archives", "previews"])
        #expect(desk.syncer.paths.isEmpty)
        #expect(desk.ask().text == nil)
        #expect(desk.world.attached.isEmpty)
        desk.context.send(.pathLost(device: "disk555s1"))
        Thread.sleep(forTimeInterval: 0.4)
        #expect(desk.attachments.value == 0, "the loss of the copy ended the hold")
    }

    /// The checks before the search for programs refuse too.
    @Test func everyRefusalComesAfterTheFlush() throws {
        let desk = try Desk()
        desk.seen.update { $0.lsofExit = 124 }
        desk.syncer.isBlocked.update { $0 = true }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { desk.syncer.isBlocked.update { $0 = false } }
        #expect(desk.ask().text?.contains("cannot find out which programs use") == true)
        #expect(desk.syncer.paths.contains(desk.world.config.root))
        #expect(desk.world.attached == ["archives", "previews"])
    }

    @Test func anOldAgentIsNamedAndNothingIsClosed() throws {
        let desk = try Desk()
        let label = "io.github.rudironsoni.xcode-offload.mounts-user"
        let home = desk.world.config.home
        let plist: [String: Any] = ["Label": label, "ProgramArguments": ["/opt/xcode-offload", "mounts", "agent", "--home", home]]
        let file = home + "/Library/LaunchAgents/\(label).plist"
        try FileManager.default.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: file))
        desk.syncer.isBlocked.update { $0 = true }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { desk.syncer.isBlocked.update { $0 = false } }
        let answer = desk.ask()
        #expect(answer.text?.contains("Run macos-offload mounts repair --load once") == true)
        #expect(answer.seconds < 1.5)
        #expect(desk.syncer.paths.contains(desk.world.config.root), "a forced unmount goes on, so the data has to be safe")
        #expect(desk.world.attached == ["archives", "previews"])
        #expect(!desk.world.changes.contains { $0.contains("bootout") })
    }

    @Test func aDiskThatStaysIsMountedAndReportedOnceAtTheLimit() throws {
        var limits = Desk.limits
        limits.answer = 1.5
        limits.hold = 2
        let desk = try Desk(limits: limits)
        #expect(desk.ask().text == nil)
        for _ in 0..<5 { desk.context.trigger(); usleep(200_000) }
        #expect(desk.attachments.value == 0)
        waitFor("mounted again") { desk.world.attached == ["archives", "previews"] }
        waitFor("a notification") { !desk.alerts.isEmpty }
        Thread.sleep(forTimeInterval: 2.5)
        #expect(desk.attachments.value == 2)
        #expect(desk.alerts.count == 1)
        #expect(desk.alerts.first?.contains("macOS did not eject") == true)
        #expect(EjectLimits().hold == 15)
    }

    /// The path is gone, and the event of it did not come.
    @Test func aDiskThatLeftIsNotReportedAtTheLimit() throws {
        var limits = Desk.limits
        limits.answer = 0.5
        limits.hold = 0.8
        let desk = try Desk(limits: limits)
        #expect(desk.ask().text == nil)
        desk.present.update { $0 = false }
        waitFor("the lock is free") {
            (try? MountLifecycleFiles.withLock(config: desk.world.config, fileManager: .default, timeoutSeconds: 0) {}) != nil
        }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!desk.alerts.contains { $0.contains("did not eject") })
    }

    @Test func aRefusalOfOurOwnEjectIsReportedAndEverythingComesBack() throws {
        var limits = Desk.limits
        limits.answer = 0.5
        let desk = try Desk(limits: limits)
        desk.refusal.update { $0 = "Editor has it open" }
        desk.syncer.isBlocked.update { $0 = true }
        #expect(desk.ask().text == EjectText.saving)
        desk.syncer.isBlocked.update { $0 = false }
        waitFor("mounted again") { desk.world.attached == ["archives", "previews"] }
        waitFor("a notification") { !desk.alerts.isEmpty }
        #expect(desk.ejects.value.count == 1)
        #expect(desk.alerts.count == 1)
        #expect(desk.alerts.first?.contains("Editor has it open") == true)
    }

    /// The SSD lost its path, and then the disk itself or another volume on it was refused.
    @Test(arguments: [true, false])
    func aDiskThatOnlyLostItsVolumeIsReported(eventComesFirst: Bool) throws {
        var limits = Desk.limits
        limits.answer = 0.5
        let desk = try Desk(limits: limits)
        desk.refusal.update { $0 = "Resource busy" }
        desk.duringEject.update {
            $0 = { [weak desk] in
                desk?.present.update { $0 = false }
                if eventComesFirst { desk?.context.send(.pathLost(device: "disk987s1")) }
            }
        }
        desk.syncer.isBlocked.update { $0 = true }
        #expect(desk.ask().text == EjectText.saving)
        desk.syncer.isBlocked.update { $0 = false }
        waitFor("a notification", 5) { !desk.alerts.isEmpty }
        if !eventComesFirst { desk.context.send(.pathLost(device: "disk987s1")) }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(desk.alerts.count == 1)
        #expect(desk.alerts.first?.contains("Do not unplug it yet") == true)
        #expect(desk.alerts.first?.contains("Resource busy") == true)
        #expect(desk.ejects.value.count == 1)
        waitFor("the lock is free", 5) {
            (try? MountLifecycleFiles.withLock(config: desk.world.config, fileManager: .default, timeoutSeconds: 0) {}) != nil
        }
    }

    /// macOS answered too late, or the cable was pulled after everything was closed.
    @Test func aRefusalForADiskThatIsGoneIsNoFailure() throws {
        var limits = Desk.limits
        limits.answer = 0.5
        let desk = try Desk(limits: limits)
        desk.refusal.update { $0 = "macOS did not answer in time" }
        desk.duringEject.update { $0 = { [weak desk] in desk?.present.update { $0 = false }; desk?.isConnected.update { $0 = false } } }
        desk.syncer.isBlocked.update { $0 = true }
        #expect(desk.ask().text == EjectText.saving)
        desk.syncer.isBlocked.update { $0 = false }
        waitFor("a notification", 5) { !desk.alerts.isEmpty }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(desk.alerts.count == 1)
        #expect(desk.alerts.first?.contains("You can unplug") == true)
    }

    // MARK: - the end of the agent

    @Test func theEndOfTheAgentSavesAndDetachesNothing() throws {
        let desk = try Desk()
        let install = try OtherHolder(desk.world.config)
        desk.context.stop()
        waitFor("the exit") { !desk.exits.value.isEmpty }
        let mounts = try ManagedMounts.installed(config: desk.world.config).map(\.mountPoint)
        #expect(Set(desk.syncer.paths) == Set(mounts + [desk.world.config.root]))
        #expect(desk.exits.value == [0])
        #expect(desk.world.attached == ["archives", "previews"])
        desk.context.trigger()
        #expect(desk.context.awakeWindow() == nil)
        install.release()
    }

    /// Without the agent nobody sees the disk go, and Homebrew stops when its cache is away.
    @Test func theEndOfTheAgentTakesTheLineOfHomebrewAway() throws {
        let desk = try Desk()
        let settings = HomebrewSettings(config: desk.world.config, shared: [])
        try settings.set("/x")
        desk.context.stop()
        #expect(!FileManager.default.fileExists(atPath: settings.file))
        // A round that was still running.
        try desk.context.lifecycle.homebrew.set("/x")
        #expect(!FileManager.default.fileExists(atPath: settings.file))
        waitFor("the exit") { !desk.exits.value.isEmpty }
    }

    @Test func theEndOfTheAgentTouchesNoDiskThatIsBeingEjected() throws {
        let desk = try Desk()
        #expect(desk.ask().text == nil)
        desk.syncer.forget()
        desk.context.stop()
        waitFor("the exit") { !desk.exits.value.isEmpty }
        #expect(desk.syncer.paths.isEmpty)
    }

    @Test func aReleaseThatRunsEndsBeforeTheAgentDoes() throws {
        let desk = try Desk()
        desk.syncer.isBlocked.update { $0 = true }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            desk.context.stop()
            #expect(desk.exits.value.isEmpty)
            desk.syncer.isBlocked.update { $0 = false }
        }
        #expect(desk.ask().text == nil)
        waitFor("the exit") { desk.exits.value == [0] }
        #expect(desk.world.attached.isEmpty)
    }

    @Test func theEndOfTheAgentHasALimit() throws {
        var limits = Desk.limits
        limits.stop = 0.5
        let desk = try Desk(limits: limits)
        desk.syncer.isBlocked.update { $0 = true }
        desk.context.stop()
        waitFor("the exit", 5) { desk.exits.value == [0] }
        desk.syncer.isBlocked.update { $0 = false }
    }
}
