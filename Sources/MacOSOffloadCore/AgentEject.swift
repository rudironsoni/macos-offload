import Darwin
import Foundation

/// Seconds. macOS waits about 10 for an answer and then goes on without it.
struct EjectLimits: Sendable {
    var answer: TimeInterval = 7.5
    var lock: TimeInterval = 2
    var look: TimeInterval = 5
    /// Parts of macOS look at the SSD right after its images left. Measured with 8 images: 8 of 30
    /// ejects failed when we answered at once, and none of 30 after this pause.
    var settle: TimeInterval = 0.5
    var finish: TimeInterval = 60
    /// From the request. macOS can still wait for another program.
    var hold: TimeInterval = 15
    /// launchd kills after 20.
    var stop: TimeInterval = 10
}

/// What the agent asks of macOS. Tests replace it.
struct EjectHooks: Sendable {
    /// The BSD name of the volume that holds this path, and its mount point. Never waits.
    var volume: @Sendable (String) -> (device: String, mountPoint: String)? = { path in
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let names: (String, String) = withUnsafePointer(to: &info) { pointer in
            let raw = UnsafeRawPointer(pointer)
            let from = raw + MemoryLayout<statfs>.offset(of: \.f_mntfromname)!
            let on = raw + MemoryLayout<statfs>.offset(of: \.f_mntonname)!
            return (String(cString: from.assumingMemoryBound(to: CChar.self)), String(cString: on.assumingMemoryBound(to: CChar.self)))
        }
        return (DiskFamily.name(names.0), names.1)
    }
    /// Unmounts and ejects the whole disk without force. Returns why macOS refused, or nil.
    var eject: @Sendable (String) -> String? = { DiskEjector().eject($0) }
    /// The disk in the user's hand, with every volume on it. Nil when it is gone.
    var physicalDisk: @Sendable (String) -> String? = { DiskFamily.chain($0).last }
    var exit: @Sendable (Int32) -> Void = { Darwin.exit($0) }
}

/// The answer to one request. The approval queue waits for it with a limit.
final class EjectAnswer: @unchecked Sendable {
    let start = DispatchTime.now()
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var refusal: String?
    private var isFinished = false

    func finish(_ refusal: String?) {
        lock.withLock {
            guard !isFinished else { return }
            isFinished = true
            self.refusal = refusal
            done.signal()
        }
    }

    /// False when the time is over. `refusal` is valid after true.
    func wait(until limit: DispatchTime) -> Bool { done.wait(timeout: limit) == .success }
    var text: String? { lock.withLock { refusal } }
}

enum EjectText {
    static let saving = "macos-offload is still saving. It ejects the disk when it is done"
    static let working = "macos-offload is still working. Try again when it is done."
    static let oldAgent = "An old agent is installed. Run macos-offload mounts repair --load once, then eject again."
    static let stopping = "macos-offload is closing. Try again in a moment."

    static func stays(_ name: String, _ lines: String) -> String { "\(name) cannot be ejected. To continue:\n\(lines)" }
    static func inUse(_ name: String, _ lines: String) -> String { "\(name) is in use. Nothing was closed. To continue:\n\(lines)" }
}

enum EjectProblem: Sendable {
    /// Somebody or something is in the way, with what to do about it.
    case blocked(String)
    /// We agreed, and the SSD is still there. What macOS said, if it said anything.
    case notEjected(String?)
}

/// One eject of the SSD: which disk, and what belongs to it.
struct EjectJob: Sendable {
    let answer: EjectAnswer
    let device: String
    let mountPoint: String
    let config: StorageConfig
    let saved: MountConfiguration
    var name: String { (mountPoint as NSString).lastPathComponent }
}

extension MountAgentContext {
    /// Called on the approval queue. Nil lets macOS go on. Everything that can wait for a disk, a
    /// program or a lock runs on another thread, and this one waits with a limit.
    func mayUnmount(device: String) -> String? {
        let answer = EjectAnswer()
        guard let job = job(for: DiskFamily.name(device), answer: answer) else { return nil }
        endFailedHold()
        let first: [AgentState.Action] = eventLock.withLock {
            ejectAnswer = answer
            // A second request during `finishing` waits for the same work.
            if case .none = state.eject { (ejectJob, ejectProblem) = (job, nil) }
            return next(.requested(device: job.device))
        }
        perform(first)
        if first.contains(.release) { release(job) }
        if !answer.wait(until: answer.start + limits.answer) {
            let late = send(.outOfTime)
            // Without an action the result came in this moment, and its answer is on the way.
            if late.isEmpty { _ = answer.wait(until: .now() + 1) }
        }
        let text = answer.text
        let time = Double(DispatchTime.now().uptimeNanoseconds - answer.start.uptimeNanoseconds) / 1e9
        // verify-agent.sh reads this line.
        logger.notice("eject answer: \(text == nil ? "yes" : "no", privacy: .public) after \(String(format: "%.2f", time), privacy: .public) s")
        return text
    }

    /// Nil when the disk is not the one with our root: another disk, or a copy with the same UUID.
    private func job(for device: String, answer: EjectAnswer) -> EjectJob? {
        guard let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else { return nil }
        let known = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.rootPath ?? config.root
        // Only a disk that moved since the last reconcile needs the slow lookup.
        let root = FileManager.default.fileExists(atPath: known) ? known : actions.effectiveConfig(config).root
        guard let volume = hooks.volume(root), volume.device == device else { return nil }
        let current = actions.withEarlierRoots(config.replacingRoot(root), volumeUUID: saved.volumeUUID)
        return EjectJob(answer: answer, device: device, mountPoint: volume.mountPoint, config: current, saved: saved)
    }

    private func release(_ job: EjectJob) {
        do {
            let installed = try ManagedMounts.installed(config: job.config)
            let isEmpty = try attached(installed).isEmpty
            if isEmpty, flusher.inProgress.count == 0 {
                let lock = LifecycleLock(config: config)
                do {
                    try lock.acquire(timeoutSeconds: 0)
                    // Nobody ejects next to us. An attach that was stopped can still end, so the worker looks again.
                    lock.release()
                } catch {
                    // Work of this process has to end first, and so has a process that only looks.
                    if !LifecycleLock.isHeldHere(config) {
                        guard (try? lock.acquire(timeoutSeconds: 0, shared: true)) != nil else { return agreeIfStillEmpty(installed) }
                        lock.release()
                    }
                }
            }
            let flush = FlushResult(limit: .now() + limits.finish)
            DispatchQueue.global(qos: .userInitiated).async { [self] in flush.finish(self.flushAll(installed, root: job.config.root)) }
            guard isEmpty || LegacyInstall(config: config).agents.isEmpty else {
                DispatchQueue.global(qos: .userInitiated).async { [self] in block(EjectText.oldAgent, after: flush) }
                return
            }
            queue.async { [self] in
                retryWorkItem?.cancel()
                retryWorkItem = nil
                do { try close(job, installed: installed, flush: flush) } catch { block(actions.describe(error), after: flush) }
            }
        } catch { block(actions.describe(error)) }
    }

    /// Our own command has the lock while it ejects, so nobody can wait for it here.
    private func agreeIfStillEmpty(_ installed: [ManagedMount]) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            pause()
            do {
                if try attached(installed).isEmpty { send(.closed) } else { block(EjectText.working) }
            } catch { block(actions.describe(error)) }
        }
    }

    /// On the worker. Ends with exactly one `closed` or `blocked`.
    private func close(_ job: EjectJob, installed: [ManagedMount], flush: FlushResult) throws {
        let end: ContinuousClock.Instant = .now + .seconds(limits.finish)
        let lock = LifecycleLock(config: config)
        while true {
            do { try lock.acquire(timeoutSeconds: limits.lock); break } catch let error as CommandError where error.exitCode == 75 {
                // Our own flush has it. That ends, and is no reason to refuse.
                guard LifecycleLock.isHeldHere(config), .now < end else {
                    return block(EjectText.working, after: flush)
                }
            }
        }
        keep(lock)
        try lock.run {
            try MountOperation.requireClear(config)
            let prep = actions.preparation(job.config, mounts: installed)
            var closer = actions
            closer.ejectPatience = min(actions.ejectPatience, 2)
            var open = try attached(installed)
            var isFirst = true
            while true {
                let scope = EjectScope(volume: job.mountPoint, device: job.device, mounts: open, installed: installed,
                                       config: job.config, saved: job.saved)
                func inTheWay() throws -> String {
                    let window = PowerWindow(deadline: .now + .seconds(limits.look)) { true }
                    return try PowerWindow.$current.withValue(window) { try actions.blockers(scope, stopped: nil, prep: prep) }
                }
                if !open.isEmpty {
                    let found: String
                    do { found = try inTheWay() } catch {
                        throw CommandError("macos-offload cannot find out which programs use \(job.name). Try again in a moment.", exitCode: 75)
                    }
                    guard found.isEmpty else {
                        return block(isFirst ? EjectText.inUse(job.name, found) : EjectText.stays(job.name, found), after: flush)
                    }
                }
                if let error = flush.wait() { throw CommandError("\(job.name) cannot be saved. \(error)", exitCode: 74) }

                for mount in open { try StorageTransfer.checkPath(mount.mountPoint, below: config.home) }
                var late = ""
                let left = closer.closeImages(open, config: job.config, flusher: flusher) { _, _ in
                    late = (try? inTheWay()) ?? ""
                    return !late.isEmpty || .now >= end
                }
                guard left.isEmpty else {
                    let reasons = left.compactMap { $0.error?.message }.joined(separator: "\n")
                    let work = closer.systemWork(in: open) ?? "A system process keeps it in use. Try again in a moment."
                    return block(late.isEmpty ? "\(job.name) cannot be ejected. \(work)\n\(reasons)"
                        : EjectText.stays(job.name, late))
                }
                pause()
                // The request stopped a mount in the middle, and macOS still attaches that image.
                open = try attached(installed)
                if open.isEmpty { break }
                guard .now < end else { throw CommandError("an image was attached again. Try again.", exitCode: 75) }
                isFirst = false
            }
            while flusher.inProgress.count > 0 {
                guard .now < end else { throw CommandError("macOS is still writing to \(job.name). Try again later.", exitCode: 75) }
                usleep(20_000)
            }
            try writeWaiting(job)
            send(.closed)
        }
    }

    private func pause() { Thread.sleep(forTimeInterval: limits.settle) }

    /// Without an error, so that the loss of the SSD is no surprise.
    private func writeWaiting(_ job: EjectJob) throws {
        let snapshot = MountLifecycleSnapshot(state: .waitingForVolume, rootPath: job.config.root, volumeUUID: job.saved.volumeUUID, mountedIDs: [])
        try actions.writeLifecycleSnapshot(snapshot: snapshot, config: config)
    }

    private func attached(_ mounts: [ManagedMount]) throws -> [ManagedMount] {
        let list = try actions.state.attachments()
        return mounts.filter { !list.attachments(of: $0, probe: actions.probe).isEmpty }
    }

    /// Needs no lock, because it changes no mounts. Whatever macOS does next, the data is safe.
    private func flushAll(_ mounts: [ManagedMount], root: String) -> String? {
        let errors = FlushResult()
        guard let mine = try? attached(mounts).filter({ !$0.readOnlyRuntime }),
              let table = try? actions.state.mounts() else { return "The list of images cannot be read." }
        let work = OperationQueue()
        work.maxConcurrentOperationCount = 8
        work.qualityOfService = .userInitiated
        for mount in mine where table.entry(at: mount.mountPoint) != nil {
            work.addOperation { [flusher, probe = actions.probe] in
                // A folder of a connection that is gone has nothing left to save.
                if let error = flusher.sync(mount.mountPoint).error, !probe.isDead(mountPoint: mount.mountPoint) { errors.finish(error) }
            }
        }
        work.waitUntilAllOperationsAreFinished()
        return errors.now ?? flusher.sync(root).error
    }

    private func keep(_ lock: LifecycleLock) { eventLock.withLock { heldLock = lock } }

    /// macOS ignores a refusal when the unmount is forced, but it waits for the answer. So the data is
    /// saved first. When that takes too long the answer still has the reason.
    private func block(_ reason: String, after flush: FlushResult? = nil) {
        eventLock.withLock { ejectProblem = .blocked(reason) }
        _ = flush?.wait()
        send(.blocked)
    }

    @discardableResult
    func send(_ event: AgentState.Event) -> [AgentState.Action] {
        let actions = eventLock.withLock { next(event) }
        perform(actions)
        return actions
    }

    /// The caller holds the event lock.
    func next(_ event: AgentState.Event) -> [AgentState.Action] {
        let actions = state.next(event)
        if actions.contains(.cancelMounts) { generation += 1 }
        return actions
    }

    func perform(_ actions: [AgentState.Action]) {
        for action in actions {
            let (answer, job) = eventLock.withLock { (ejectAnswer, ejectJob) }
            switch action {
            // The caller of these events does the work: it has the ticket or the request.
            case .cancelMounts, .prepareSleep, .allowSleep, .release: break
            case .mount: mountSoon()
            case .approve: answer?.finish(nil)
            case .refuse: answer?.finish(refusal())
            case .startHold(let hold): startHold(hold, answer: answer)
            case .ejectDisk: if let job { ejectDisk(job) }
            case .freeLock:
                let lock = eventLock.withLock { () -> LifecycleLock? in
                    defer { heldLock = nil }
                    return heldLock
                }
                lock?.release()
            case .report: if let job { report(job) }
            case .flushAndExit: flushAndExit()
            case .exit: exitAfterAnswer()
            }
        }
    }

    private func refusal() -> String {
        eventLock.withLock {
            if case .blocked(let reason) = ejectProblem { return reason }
            if case .finishing = state.eject { return EjectText.saving }
            return EjectText.stopping
        }
    }

    /// DispatchTime stops while the Mac sleeps, and so does the eject.
    private func startHold(_ hold: Int, answer: EjectAnswer?) {
        // After a refusal nobody waits since the request. Our own eject begins now.
        let isWaiting = answer.map { $0.start + limits.answer > .now() } ?? false
        let start: DispatchTime = isWaiting ? answer?.start ?? .now() : .now()
        let limit: DispatchTime = start + limits.hold
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: limit) { [weak self] in self?.endHold(hold, reason: nil) }
    }

    private func endHold(_ hold: Int, reason: String?) {
        guard let job = eventLock.withLock({ () -> EjectJob? in
            guard case .handedOver(_, hold) = state.eject else { return nil }
            ejectProblem = .notEjected(reason)
            return ejectJob
        }) else { return }
        // The event of the loss can still be on its way.
        if hooks.volume(job.mountPoint)?.device == job.device { send(.holdEnded(hold)) } else { send(.pathLost(device: job.device)) }
    }

    /// Without the lock we agreed for the eject of another process. When that one gives up it mounts
    /// everything again: the images need their flush, and the next eject has to close them.
    func endFailedHold() {
        let current = eventLock.withLock { () -> (hold: Int, job: EjectJob)? in
            guard heldLock == nil, case .handedOver(_, let hold) = state.eject, let ejectJob else { return nil }
            return (hold, ejectJob)
        }
        guard let current, let installed = try? ManagedMounts.installed(config: current.job.config),
              let returned = try? attached(installed), !returned.isEmpty else { return }
        send(.imagesReturned(current.hold))
    }

    /// Nobody asks macOS any more, so the agent does. Our own approval says yes at once.
    private func ejectDisk(_ job: EjectJob) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let disk = hooks.physicalDisk(job.device)
            var refusal: String?
            do {
                let target = try actions.ejectTarget(job.config, saved: job.saved)
                guard DiskFamily.name(target.DeviceNode) == job.device else { throw CommandError("the disk changed", exitCode: 75) }
                refusal = hooks.eject(job.device)
            } catch { refusal = actions.describe(error) }
            let isThere = hooks.volume(job.mountPoint)?.device == job.device
            // An answer that came too late, for a disk that left.
            if !isThere, let disk, hooks.physicalDisk(disk) == nil { refusal = nil }
            guard let refusal else {
                _ = lifecycle.notify("You can unplug \(job.name) now.", title: "\(job.name) is ejected")
                return
            }
            // Our own request was approved, which started a new hold.
            let (hold, isReported) = eventLock.withLock { () -> (Int?, Bool) in
                if case .handedOver(_, let hold) = state.eject { return (hold, false) }
                return (nil, reported === job.answer)
            }
            if isThere, let hold { return endHold(hold, reason: refusal) }
            // The volume left and the disk did not, so the end of the hold says nothing.
            if !isReported { notifyHalfEjected(job, refusal: refusal) }
        }
    }

    private func notifyHalfEjected(_ job: EjectJob, refusal: String) {
        let table = (try? actions.state.mounts()) ?? []
        let others = actions.diskSiblings(job.device, table).map(\.mountPoint)
        let prep = EjectPreparation(runner: actions.runner)
        let users = others.isEmpty ? "" : prep.advice(prep.holders(on: others, ignoring: []))
        let step = users.isEmpty ? "Eject the disk in Disk Utility." : "To continue:\n\(users)\n  then eject the disk in Disk Utility"
        _ = lifecycle.notify("macOS did not eject the disk of \(job.name). Do not unplug it yet.\n\(refusal)\n\(step)",
                             title: "\(job.name) was not ejected")
    }

    private func report(_ job: EjectJob) {
        guard let problem = eventLock.withLock({ () -> EjectProblem? in
            defer { ejectProblem = nil }
            if ejectProblem != nil { reported = job.answer }
            return ejectProblem
        }) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let title = "\(job.name) was not ejected"
            switch problem {
            case .blocked(let reason): _ = lifecycle.notify(reason, title: title)
            case .notEjected(let reason):
                let prep = EjectPreparation(runner: actions.runner)
                let users = prep.advice(prep.holders(on: [job.mountPoint], ignoring: []))
                let step = users.isEmpty ? "Try again in a moment." : "To continue:\n" + users
                _ = lifecycle.notify((["macOS did not eject \(job.name)."] + [reason, step].compactMap { $0 }).joined(separator: "\n"), title: title)
            }
        }
    }

    /// SIGTERM comes from an upgrade, a repair, a logout and a shutdown. Builds keep their folders.
    func stop() {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limits.stop) { [hooks] in hooks.exit(0) }
        // After this nobody sees the disk go.
        try? lifecycle.homebrew.end()
        send(.stop)
    }

    private func flushAndExit() {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let current = actions.effectiveConfig(config)
            if let installed = try? ManagedMounts.installed(config: current) { _ = flushAll(installed, root: current.root) }
            exitAfterAnswer()
        }
    }

    /// macOS has to get the answer first.
    private func exitAfterAnswer() { DiskApproval.queue.async { [hooks] in hooks.exit(0) } }
}

/// The first error of a flush, and its end.
private final class FlushResult: @unchecked Sendable {
    private let done = DispatchGroup()
    private let lock = NSLock()
    private var error: String?
    private var isDone = false
    /// A flush cannot be stopped, but the wait for it can.
    private let limit: DispatchTime

    init(limit: DispatchTime = .distantFuture) {
        self.limit = limit
        done.enter()
    }

    deinit { if !isDone { done.leave() } }

    func finish(_ error: String?) {
        lock.withLock {
            if self.error == nil { self.error = error }
            guard !isDone else { return }
            isDone = true
            done.leave()
        }
    }

    var now: String? { lock.withLock { error } }

    func wait() -> String? {
        guard done.wait(timeout: limit) == .success else { return "macOS is still writing to it. Try again later." }
        return now
    }
}
