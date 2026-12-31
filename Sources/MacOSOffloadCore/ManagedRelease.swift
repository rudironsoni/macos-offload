import Foundation

/// The one way to close our images. The caller holds the lifecycle lock.
///
/// It returns only when no work is left: a flush and an unmount cannot be stopped. Who has to
/// answer in time runs it on another thread and waits with a limit of its own.
struct ManagedRelease: Sendable {
    struct Outcome: Sendable {
        let id: String
        /// Nil when nothing of the image is attached any more.
        let error: CommandError?
        /// False when the image went away before we could close it, so its last changes can be lost.
        var isClosed = false
    }

    let state: MountStateReading
    let releaser: ImageReleasing
    /// Flushes each image before its release. Nil when the caller did that.
    var flusher: MountFlusher?
    /// One at a time is four times slower, and more did not help an idle Mac.
    var width = 8
    var probe: MountProbing = SystemMountProbe()

    /// Closes everything that can be closed. An image that fails does not stop the others, except
    /// that simulators keep the runtimes and the Xcode that they use. `progress` gets each result
    /// at once, one at a time, on another thread. With `patience`, a busy image gives its place to
    /// the next one after that time. Without a deadline, only the patience counts.
    func release(
        _ mounts: [ManagedMount], deadline: ContinuousClock.Instant? = nil, patience: Duration? = nil,
        progress: (@Sendable (Outcome) -> Void)? = nil
    ) -> [Outcome] {
        let results = Results(progress)
        guard !DiskApproval.isCurrentQueue else {
            for mount in mounts { results.add(Outcome(id: mount.id, error: Self.onApprovalQueue)) }
            return mounts.detachOrder.compactMap { results[$0] }
        }
        let window = PowerWindow.current
        let hasLock = MountLifecycleFiles.hasLock
        // Not concurrentPerform: that never runs more than one for each core, and these only wait.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = width
        queue.qualityOfService = .userInitiated
        var simulators: [Operation] = []
        var runtimes: [Operation] = []
        for mount in mounts.detachOrder {
            let isProvider = mount.isUsedBySimulators
            let operation = BlockOperation {
                // Task-local values do not reach this thread.
                PowerWindow.$current.withValue(window) {
                    MountLifecycleFiles.$hasLock.withValue(hasLock) {
                        // A runtime that stayed used up the time for the Xcode, which is no problem of its own.
                        let isLate = mount.id == "xcode-apps" && deadline.map { .now >= $0 } == true
                        let isNeeded = isProvider && mounts.contains { ($0.isDeviceSet || isLate && $0.isRuntime) && results[$0]?.error != nil }
                        results.add(isNeeded
                            ? Outcome(id: mount.id, error: Self.isNeeded(mount))
                            : outcome(mount) { try start(mount, deadline: deadline, patience: patience) })
                    }
                }
            }
            if isProvider { simulators.forEach(operation.addDependency) }
            if mount.id == "xcode-apps" { runtimes.forEach(operation.addDependency) }
            if mount.isDeviceSet { simulators.append(operation) }
            if mount.isRuntime { runtimes.append(operation) }
            queue.addOperation(operation)
        }
        queue.waitUntilAllOperationsAreFinished()
        return mounts.detachOrder.compactMap { results[$0] }
    }

    static func isNeeded(_ mount: ManagedMount) -> CommandError {
        CommandError("a simulator folder that needs \(mount.id) is still mounted", exitCode: 75)
    }

    private static let onApprovalQueue = CommandError("images cannot be closed on the approval queue", exitCode: 70)

    private func start(_ mount: ManagedMount, deadline: ContinuousClock.Instant?, patience: Duration?) throws -> Bool {
        let now = ContinuousClock.now
        if let deadline, now >= deadline {
            throw CommandError("out of time: no time left to close \(mount.id)", exitCode: 75)
        }
        let limits: [ContinuousClock.Instant] = [deadline, patience.map { now + $0 }].compactMap { $0 }
        return try release(mount, deadline: limits.min() ?? now)
    }

    private func outcome(_ mount: ManagedMount, _ work: () throws -> Bool) -> Outcome {
        do { return Outcome(id: mount.id, error: nil, isClosed: try work()) } catch {
            return Outcome(id: mount.id, error: error as? CommandError ?? CommandError(error.localizedDescription, exitCode: 70))
        }
    }

    /// Never forced: a program that keeps a file open keeps its image. Everything else that macOS
    /// refuses is tried again until the deadline, and at least once. False when the image was not closed
    /// by us but went away.
    @discardableResult
    func release(_ mount: ManagedMount, deadline: ContinuousClock.Instant) throws -> Bool {
        guard !DiskApproval.isCurrentQueue else { throw Self.onApprovalQueue }
        if let flusher, !mount.readOnlyRuntime, try state.mounts().entry(at: mount.mountPoint) != nil,
           try attachment(of: mount) != nil {
            try PowerWindow.check()
            if let error = flusher.sync(mount.mountPoint).error { throw CommandError(error, exitCode: 74) }
        }
        // The mount can change hands meanwhile, so each try looks again.
        var isWritten = false
        var isEjected = false
        func look() throws -> DiskImageAttachment? {
            let found = try attachment(of: mount)
            // Mounted again is in use again, whatever we closed before.
            if found?.mountPoints.isEmpty == false { (isWritten, isEjected) = (false, false) }
            return found
        }
        while let attachment = try look() {
            try PowerWindow.check()
            let refusal: String
            if let device = attachment.wholeDisk ?? attachment.devices.first {
                let isMounted = !attachment.mountPoints.isEmpty
                let result = try releaser.attempt(attachment, device: device, at: isMounted ? mount.mountPoint : nil, force: false)
                isWritten = isWritten || result.unmounted
                // macOS can list the image for a moment longer.
                isEjected = isEjected || result.ejected
                if try look() == nil { break }
                refusal = result.refusal ?? "image still attached after eject: \(attachment.imagePath)"
            } else {
                refusal = "attached image has no device to eject: \(attachment.imagePath)"
            }
            guard ContinuousClock.now < deadline else { throw CommandError(refusal, exitCode: 75) }
            usleep(200_000)
        }
        // Everything else is a disk that went away, before or during this.
        guard isWritten, isEjected else { return false }
        InUseMark.clear(on: mount.imagePath)
        return true
    }

    /// The attached image of this mount, or nil when nothing is attached and the folder is free.
    /// Throws when something else is mounted there, or when our image is mounted somewhere else.
    func attachment(of mount: ManagedMount) throws -> DiskImageAttachment? {
        let isMounted = try state.mounts().entry(at: mount.mountPoint) != nil
        let attached = try state.attachments().attachments(of: mount, probe: probe)
        let here = attached.first { $0.mountPoints.contains { PathMatching.same($0, mount.mountPoint) } }
        if isMounted, here == nil {
            throw CommandError("refusing to detach mountpoint from a different backend: \(mount.mountPoint)", exitCode: 78)
        }
        if let elsewhere = attached.first(where: { !$0.mountPoints.isEmpty }), here == nil {
            throw CommandError(
                "image still attached outside the managed mount, at \(elsewhere.mountPoints.joined(separator: ", ")). "
                    + "Check Disk Utility: \(mount.imagePath)",
                exitCode: 75
            )
        }
        return here ?? attached.first
    }
}

extension ManagedMount {
    /// Closing one of these under a simulator folder that stays breaks its simulators.
    var isUsedBySimulators: Bool { isRuntime || id == "xcode-apps" }
}

private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [String: ManagedRelease.Outcome] = [:]
    private let progress: (@Sendable (ManagedRelease.Outcome) -> Void)?

    init(_ progress: (@Sendable (ManagedRelease.Outcome) -> Void)?) { self.progress = progress }

    subscript(mount: ManagedMount) -> ManagedRelease.Outcome? { lock.withLock { outcomes[mount.id] } }

    func add(_ outcome: ManagedRelease.Outcome) {
        lock.withLock {
            outcomes[outcome.id] = outcome
            progress?(outcome)
        }
    }
}
