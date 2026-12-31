import DiskArbitration
import Foundation
import OSLog
import IOKit.pwr_mgt

public struct MountAgent {
    /// Seconds from the end of one flush of the mounted images to the next. What was written since
    /// the last flush is lost when the disk is pulled. An idle flush costs less than 1 ms.
    public static let defaultFlushInterval: TimeInterval = 1
    static let flushLeeway = DispatchTimeInterval.milliseconds(100)

    private let actions: MountActions
    private let flusher: MountFlusher
    private let flushInterval: TimeInterval

    public init(
        actions: MountActions = MountActions(),
        flusher: MountFlusher = MountFlusher(),
        flushInterval: TimeInterval = MountAgent.flushInterval(from: ProcessInfo.processInfo.environment)
    ) {
        self.actions = actions
        self.flusher = flusher
        self.flushInterval = flushInterval
    }

    /// MACOS_OFFLOAD_FLUSH_SECONDS overrides the interval; 0 turns the flush off.
    public static func flushInterval(from environment: [String: String]) -> TimeInterval {
        guard let raw = environment["MACOS_OFFLOAD_FLUSH_SECONDS"], let seconds = TimeInterval(raw), seconds >= 0 else {
            return defaultFlushInterval
        }
        return seconds
    }

    public func run(config: StorageConfig) throws -> Never {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            throw CommandError("cannot create Disk Arbitration session", exitCode: 70)
        }

        AgentLifecycle.recordStart(config)
        let effectiveRoot = EffectiveRootCache()
        let context = MountAgentContext(actions: actions, config: config, effectiveRoot: effectiveRoot, flusher: flusher)
        let flushTimer = startFlushTimer(config: config, effectiveRoot: effectiveRoot, context: context)
        defer { flushTimer?.cancel() }
        let opaque = Unmanaged.passRetained(context).toOpaque()
        defer {
            DASessionUnscheduleFromRunLoop(
                session,
                CFRunLoopGetCurrent(),
                CFRunLoopMode.defaultMode.rawValue
            )
            Unmanaged<MountAgentContext>.fromOpaque(opaque).release()
        }

        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        context.connection = IORegisterForSystemPower(opaque, &port, mountAgentPowerEvent, &notifier)
        guard context.connection != 0, let port else {
            throw CommandError("cannot register mount agent for sleep and wake", exitCode: 70)
        }
        let source = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        defer {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .defaultMode)
            IODeregisterForSystemPower(&notifier)
            IONotificationPortDestroy(port)
            IOServiceClose(context.connection)
        }
        let timer = context.startLifecycleTimer()
        defer { timer.cancel() }

        DARegisterDiskAppearedCallback(session, nil, mountAgentDiskEvent, opaque)
        DARegisterDiskDisappearedCallback(session, nil, mountAgentDiskGone, opaque)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, mountAgentDescriptionChanged, opaque)
        DASessionScheduleWithRunLoop(
            session,
            CFRunLoopGetCurrent(),
            CFRunLoopMode.defaultMode.rawValue
        )
        guard let approval = DiskApprovalListener(decide: { context.mayUnmount(device: $0) }) else {
            throw CommandError("cannot ask macOS for a say in ejects", exitCode: 70)
        }
        context.onSavedDisk = { approval.watch($0) }
        context.watchSavedDisk()
        // An empty handler and not SIG_IGN: children would inherit that.
        signal(SIGTERM) { _ in }
        let end = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        end.setEventHandler { context.stop() }
        end.resume()
        defer { end.cancel() }
        context.trigger()
        CFRunLoopRun()
        throw CommandError("mount agent run loop stopped unexpectedly", exitCode: 70)
    }
}

extension MountAgent {
    /// Skip a tick when another operation owns the lifecycle lock.
    func startFlushTimer(config: StorageConfig, effectiveRoot: EffectiveRootCache, context: MountAgentContext) -> DispatchSourceTimer? {
        guard flushInterval > 0 else {
            return nil
        }
        let logger = Logger(subsystem: "io.github.rudironsoni.macos-offload", category: "mount-flush")
        let state = FlushLogState()
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "io.github.rudironsoni.macos-offload.mount-flush", qos: .utility)
        )
        timer.schedule(deadline: .now() + flushInterval, leeway: Self.flushLeeway)
        timer.setEventHandler { [flusher, actions, flushInterval, weak timer] in
            // Count from the end. After a slow flush the next one would start at once, and a
            // repair or eject would never get the lock.
            defer { timer?.schedule(deadline: .now() + flushInterval, leeway: Self.flushLeeway) }
            guard let window = context.awakeWindow() else { return }
            let failure: String?
            do {
                failure = try PowerWindow.$current.withValue(window) {
                    try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 0, shared: true) {
                        let current = effectiveRoot.value { actions.savingConfig(config) }
                        return try flusher.flush(config: current)
                            .compactMap { outcome in outcome.error.map { "\(outcome.path): \($0)" } }
                            .first
                    }
                }
            } catch let error as CommandError where error.exitCode == 75 {
                return
            } catch {
                failure = (error as? CommandError)?.message ?? error.localizedDescription
            }
            // Log a failure once, and its recovery once: not at every flush.
            if state.changed(to: failure) {
                if let failure {
                    logger.error("flush failed: \(failure, privacy: .public)")
                } else {
                    logger.info("flush recovered")
                }
            }
        }
        timer.resume()
        return timer
    }
}

/// Remembers where the volume is mounted until the next reconcile, so that the flush does not
/// start `diskutil` every few seconds.
final class EffectiveRootCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: StorageConfig?

    func value(_ compute: () -> StorageConfig) -> StorageConfig {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        cached = computed
        lock.unlock()
        return computed
    }

    func invalidate() {
        lock.lock()
        cached = nil
        lock.unlock()
    }
}

private final class FlushLogState: @unchecked Sendable {
    private let lock = NSLock()
    private var last: String?

    func changed(to failure: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        defer { last = failure }
        return last != failure
    }
}

/// Inherit the power transition across synchronous mount, disk and process calls.
/// A system sync already in progress may return late. No subsequent step may start.
struct PowerWindow: Sendable {
    @TaskLocal static var current: PowerWindow?
    let deadline: ContinuousClock.Instant?
    let valid: @Sendable () -> Bool

    static func check() throws {
        guard let current else { return }
        guard current.valid(), current.deadline.map({ .now < $0 }) ?? true else {
            throw CommandError("power transition expired or superseded", exitCode: 75)
        }
    }

    static func limit(_ timeout: TimeInterval?) throws -> TimeInterval? {
        try check()
        guard let deadline = current?.deadline else { return timeout }
        let remaining = ContinuousClock.now.duration(to: deadline).components
        return min(timeout ?? .infinity, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
    }
}

/// A watchdog must be able to acknowledge sleep even if the worker is in a syscall.
private final class SleepTicket: @unchecked Sendable {
    let token: Int
    private let lock = NSLock()
    private var callback: (@Sendable () -> Void)?

    init(token: Int, callback: @escaping @Sendable () -> Void) {
        self.token = token
        self.callback = callback
    }

    var pending: Bool { lock.withLock { callback != nil } }

    func finish() {
        let reply = lock.withLock {
            defer { callback = nil }
            return callback
        }
        reply?()
    }
}

final class MountAgentContext: @unchecked Sendable {
    // Power and Disk Arbitration events arrive on the main run loop, requests to unmount on the
    // approval queue. The lock invalidates old work immediately, even while the serial queue is busy.
    fileprivate var connection: io_connect_t = 0
    let config: StorageConfig
    let actions: MountActions
    let flusher: MountFlusher
    let limits: EjectLimits
    let hooks: EjectHooks
    let lifecycle: AgentLifecycle
    private let diskIsPresent: () -> Bool
    private let foldersRemain: () -> Bool
    let queue = DispatchQueue(label: "io.github.rudironsoni.macos-offload.mount-agent")
    private let homebrewQueue = DispatchQueue(label: "io.github.rudironsoni.macos-offload.homebrew")
    let logger = Logger(
        subsystem: "io.github.rudironsoni.macos-offload",
        category: "mount-agent"
    )
    let eventLock = NSLock()
    // All of these belong to the event lock.
    var state = AgentState()
    var generation = 0
    var heldLock: LifecycleLock?
    var ejectAnswer: EjectAnswer?
    var ejectJob: EjectJob?
    var ejectProblem: EjectProblem?
    /// The request whose failure the user knows.
    var reported: EjectAnswer?
    private var eventQueued = false
    /// Each power event replaces the one before it. An eject in between does not.
    private var powerEpoch = 0
    private var needsWake = false
    private var ticket: SleepTicket?
    // These belong to the serial queue.
    var retryWorkItem: DispatchWorkItem?
    private let sleepLimit: TimeInterval
    private let settleDelay: TimeInterval
    private var retryIndex = 0
    private let retryDelays: [TimeInterval]
    private var lastLoggedError: String?
    private var program = ProgramFile(Bundle.main.executablePath)
    /// Set once, before the first event. Gets the UUID of the disk to be asked about.
    var onSavedDisk: (@Sendable (String?) -> Void)?

    private let effectiveRoot: EffectiveRootCache

    init(actions: MountActions, config: StorageConfig, effectiveRoot: EffectiveRootCache, flusher: MountFlusher,
         sleepLimit: TimeInterval = 10, settleDelay: TimeInterval = 0.5,
         retryDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30], limits: EjectLimits = EjectLimits(), hooks: EjectHooks = EjectHooks()) {
        self.config = config
        self.flusher = flusher
        self.limits = limits
        self.hooks = hooks
        lifecycle = AgentLifecycle(config: config, actions: actions, flusher: flusher)
        // These note what an eject cuts off, for the notification.
        self.actions = lifecycle.actions
        diskIsPresent = { FileManager.default.fileExists(atPath: actions.effectiveConfig(config).root) }
        foldersRemain = { actions.deadFoldersRemain(config: config) }
        self.sleepLimit = sleepLimit
        self.settleDelay = settleDelay
        self.retryDelays = retryDelays
        self.effectiveRoot = effectiveRoot
    }

    /// Nil during sleep, an eject and the end of the agent.
    func awakeWindow() -> PowerWindow? {
        eventLock.withLock {
            guard state.mayMount else { return nil }
            let epoch = generation
            return PowerWindow(deadline: nil) { [weak self] in
                guard let self else { return false }
                return self.eventLock.withLock { self.generation == epoch && self.state.mayMount }
            }
        }
    }

    func trigger() {
        send(.diskChanged)
        // An image that is attached is an event too.
        guard eventLock.withLock({ heldLock == nil && state.eject != .none && !state.isStopping }) else { return }
        queue.async { [self] in endFailedHold() }
    }

    func mountSoon() {
        // The queue can wait for minutes for the lock of a copy, and the disk can be gone by then.
        if awakeWindow() != nil { homebrewQueue.async { [self] in lifecycle.refreshHomebrew() } }
        guard let window = awakeWindow(), eventLock.withLock({
            if eventQueued { return false }
            eventQueued = true
            return true
        }) else { return }
        queue.async { [self] in
            let waking = eventLock.withLock {
                eventQueued = false
                return needsWake
            }
            // An event of the meantime can have brought a newer window.
            guard window.valid() || awakeWindow() != nil else { return }
            eventLock.withLock { needsWake = false }
            retryWorkItem?.cancel()
            retryWorkItem = nil
            retryIndex = 0
            reconcile(window.valid() ? window : awakeWindow() ?? window, waking: waking)
        }
    }

    func startLifecycleTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, let window = awakeWindow(), retryWorkItem == nil else { return }
            do { try PowerWindow.$current.withValue(window) { try lifecycle.poll() } }
            catch { trigger() }
            watchSavedDisk()
            if program.isReplaced() {
                logger.info("another version is installed, launchd starts it now")
                stop()
            }
        }
        timer.resume()
        return timer
    }

    func watchSavedDisk() {
        guard let onSavedDisk else { return }
        onSavedDisk((try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default))?.volumeUUID)
    }

    func powerEvent(_ message: UInt32, token: Int = 0, acknowledge: @escaping @Sendable () -> Void) {
        // IOMessage.h uses iokit_common_msg macros that Swift cannot import.
        switch message {
        case 0xe0000270: // kIOMessageCanSystemSleep
            acknowledge()
        case 0xe0000280: // kIOMessageSystemWillSleep
            let request = SleepTicket(token: token, callback: acknowledge)
            let deadline = ContinuousClock.now + .seconds(sleepLimit)
            eventLock.lock()
            if ticket?.token == token {
                eventLock.unlock()
                return
            }
            let old = ticket
            ticket = request
            powerEpoch += 1
            needsWake = true
            let actions = next(.willSleep)
            eventLock.unlock()
            old?.finish()
            // The images are closed, and nothing may touch the SSD now.
            if actions.contains(.allowSleep) { return request.finish() }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + sleepLimit) {
                request.finish()
            }
            queue.async { [self] in
                defer { request.finish() }
                retryWorkItem?.cancel()
                retryWorkItem = nil
                effectiveRoot.invalidate()
                guard request.pending, eventLock.withLock({ state.eject == .none }) else { return }
                do { try lifecycle.sleep(deadline: deadline) { request.pending } }
                catch { logger.error("sleep preparation failed: \(String(describing: error), privacy: .public)") }
            }
        case 0xe0000300: // kIOMessageSystemHasPoweredOn, after drivers have resumed
            eventLock.lock()
            let old = ticket
            ticket = nil
            powerEpoch += 1
            let epoch = powerEpoch
            eventLock.unlock()
            old?.finish()
            queue.asyncAfter(deadline: .now() + settleDelay) { [self] in
                guard eventLock.withLock({ powerEpoch == epoch }) else { return }
                send(.hasPoweredOn)
            }
        default:
            break
        }
    }

    private func reconcile(_ window: PowerWindow, waking: Bool = false) {
        // Whatever happens next, the volume may have moved.
        effectiveRoot.invalidate()
        defer { effectiveRoot.invalidate() }
        defer { watchSavedDisk() }
        do {
            try PowerWindow.$current.withValue(window) {
                try PowerWindow.check()
                if waking { try lifecycle.wake() } else { try lifecycle.reconcile() }
            }
            retryIndex = 0
            if lastLoggedError != nil {
                logger.info("mount lifecycle recovered")
            }
            lastLoggedError = nil
        } catch {
            let message = (error as? CommandError)?.message ?? error.localizedDescription
            if lastLoggedError != message {
                logger.error("mount reconciliation failed: \(message, privacy: .public)")
                lastLoggedError = message
            }
            guard window.valid() else { return }
            // A folder of a disk that is gone stays in the way until macOS lets go of it: keep trying.
            if !foldersRemain() {
                // Exit code 78 means that the user has to change something first.
                guard (error as? CommandError)?.exitCode != 78 else { return }
                // A locked or late volume may appear without a second event, so try a few times.
                // While the disk is there, keep trying: a failed attach causes no event either.
                guard retryIndex < retryDelays.count || diskIsPresent() else { return }
            }
            let delay = retryDelays[min(retryIndex, retryDelays.count - 1)]
            retryIndex += 1
            if retryIndex == retryDelays.count, diskIsPresent() { lifecycle.announceStuck(error) }
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, window.valid() else { return }
                self.retryWorkItem = nil
                // The same error is logged only once. This tells a wait from a call that hangs.
                self.logger.notice("try \(self.retryIndex, privacy: .public) after a failure")
                self.reconcile(window)
            }
            retryWorkItem = workItem
            queue.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }
}

private func mountAgentDiskEvent(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    guard let context else {
        return
    }
    Unmanaged<MountAgentContext>.fromOpaque(context).takeUnretainedValue().diskEvent(disk)
}

private func mountAgentDiskGone(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    guard let context, let name = DADiskGetBSDName(disk) else { return }
    Unmanaged<MountAgentContext>.fromOpaque(context).takeUnretainedValue().send(.pathLost(device: String(cString: name)))
}

private func mountAgentDescriptionChanged(
    _ disk: DADisk,
    _ keys: CFArray,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else {
        return
    }
    Unmanaged<MountAgentContext>.fromOpaque(context).takeUnretainedValue().diskEvent(disk)
}

private extension MountAgentContext {
    /// A volume without a path is no longer mounted.
    func diskEvent(_ disk: DADisk) {
        let description = DADiskCopyDescription(disk) as? [CFString: Any]
        guard description?[kDADiskDescriptionVolumePathKey] == nil, let name = DADiskGetBSDName(disk) else { return trigger() }
        send(.pathLost(device: String(cString: name)))
    }
}

private func mountAgentPowerEvent(
    _ opaque: UnsafeMutableRawPointer?, _ service: io_service_t, _ message: UInt32, _ argument: UnsafeMutableRawPointer?
) {
    guard let opaque else { return }
    let context = Unmanaged<MountAgentContext>.fromOpaque(opaque).takeUnretainedValue()
    let token = Int(bitPattern: argument)
    let connection = context.connection
    context.powerEvent(message, token: token) {
        IOAllowPowerChange(connection, token)
    }
}
