import DiskArbitration
import Foundation
import OSLog
import IOKit.pwr_mgt

public struct MountAgent {
    /// Seconds between flushes of the mounted images. Lab result: without a flush, writes from
    /// the last 15 seconds and more are lost when the disk is pulled; one flush saves them.
    public static let defaultFlushInterval: TimeInterval = 5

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
        DARegisterDiskDisappearedCallback(session, nil, mountAgentDiskEvent, opaque)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, mountAgentDescriptionChanged, opaque)
        DASessionScheduleWithRunLoop(
            session,
            CFRunLoopGetCurrent(),
            CFRunLoopMode.defaultMode.rawValue
        )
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
        timer.schedule(deadline: .now() + flushInterval, leeway: .seconds(1))
        timer.setEventHandler { [flusher, actions, flushInterval, weak timer] in
            // Count from the end. After a slow flush the next one would start at once, and a
            // repair or eject would never get the lock.
            defer { timer?.schedule(deadline: .now() + flushInterval, leeway: .seconds(1)) }
            guard let window = context.awakeWindow() else { return }
            let failure: String?
            do {
                failure = try PowerWindow.$current.withValue(window) {
                    try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 0, shared: true) {
                        let current = effectiveRoot.value { actions.effectiveConfig(config) }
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
            // Log a failure once, and its recovery once: not every five seconds.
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

    /// How long one busy image may be tried. Half of what is left at most: the other images and the
    /// last flush need time too.
    static func patience(_ seconds: TimeInterval) throws -> TimeInterval {
        guard let left = try limit(nil) else { return seconds }
        return min(seconds, left / 2)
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
    // Power and Disk Arbitration events arrive on the main run loop. The lock
    // invalidates old work immediately, even while the serial queue is busy.
    fileprivate var connection: io_connect_t = 0
    private let lifecycle: AgentLifecycle
    private let diskIsPresent: () -> Bool
    private let queue = DispatchQueue(label: "io.github.rudironsoni.macos-offload.mount-agent")
    private let logger = Logger(
        subsystem: "io.github.rudironsoni.macos-offload",
        category: "mount-agent"
    )
    private let eventLock = NSLock()
    private var eventQueued = false
    private var retryWorkItem: DispatchWorkItem?
    private var generation = 0
    private var suspended = false
    private var ticket: SleepTicket?
    private let sleepLimit: TimeInterval
    private let settleDelay: TimeInterval
    private var retryIndex = 0
    private let retryDelays: [TimeInterval]
    private var lastLoggedError: String?

    private let effectiveRoot: EffectiveRootCache

    init(actions: MountActions, config: StorageConfig, effectiveRoot: EffectiveRootCache, flusher: MountFlusher,
         sleepLimit: TimeInterval = 10, settleDelay: TimeInterval = 0.5,
         retryDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30]) {
        lifecycle = AgentLifecycle(config: config, actions: actions, flusher: flusher)
        diskIsPresent = { FileManager.default.fileExists(atPath: actions.effectiveConfig(config).root) }
        self.sleepLimit = sleepLimit
        self.settleDelay = settleDelay
        self.retryDelays = retryDelays
        self.effectiveRoot = effectiveRoot
    }

    func awakeWindow() -> PowerWindow? {
        eventLock.withLock {
            guard !suspended else { return nil }
            let epoch = generation
            return PowerWindow(deadline: nil) { [weak self] in
                guard let self else { return false }
                return self.eventLock.withLock { self.generation == epoch && !self.suspended }
            }
        }
    }

    func trigger() {
        guard let window = awakeWindow(), eventLock.withLock({
            if eventQueued { return false }
            eventQueued = true
            return true
        }) else { return }
        queue.async { [self] in
            eventLock.withLock { eventQueued = false }
            guard window.valid() else { return }
            retryWorkItem?.cancel()
            retryWorkItem = nil
            retryIndex = 0
            reconcile(window)
        }
    }

    func startLifecycleTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, let window = awakeWindow(), retryWorkItem == nil else { return }
            do { try PowerWindow.$current.withValue(window) { try lifecycle.poll() } }
            catch { trigger() }
        }
        timer.resume()
        return timer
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
            suspended = true
            generation += 1
            eventLock.unlock()
            old?.finish()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + sleepLimit) {
                request.finish()
            }
            queue.async { [self] in
                defer { request.finish() }
                retryWorkItem?.cancel()
                retryWorkItem = nil
                effectiveRoot.invalidate()
                guard request.pending else { return }
                do { try lifecycle.sleep(deadline: deadline) { request.pending } }
                catch { logger.error("sleep preparation failed: \(String(describing: error), privacy: .public)") }
            }
        case 0xe0000300: // kIOMessageSystemHasPoweredOn, after drivers have resumed
            eventLock.lock()
            let old = ticket
            ticket = nil
            suspended = true
            generation += 1
            let epoch = generation
            eventLock.unlock()
            old?.finish()
            queue.asyncAfter(deadline: .now() + settleDelay) { [self] in
                guard eventLock.withLock({
                    guard generation == epoch else { return false }
                    suspended = false
                    return true
                }), let window = awakeWindow() else { return }
                retryWorkItem?.cancel()
                retryWorkItem = nil
                retryIndex = 0
                reconcile(window, waking: true)
            }
        default:
            break
        }
    }

    private func reconcile(_ window: PowerWindow, waking: Bool = false) {
        // Whatever happens next, the volume may have moved.
        effectiveRoot.invalidate()
        defer { effectiveRoot.invalidate() }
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
            // Exit code 78 means that the user has to change something first.
            guard window.valid(), (error as? CommandError)?.exitCode != 78 else { return }
            // A locked or late volume may appear without a second event, so try a few times.
            // While the disk is there, keep trying: a failed attach causes no event either.
            guard retryIndex < retryDelays.count || diskIsPresent() else { return }
            let delay = retryDelays[min(retryIndex, retryDelays.count - 1)]
            retryIndex += 1
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, window.valid() else { return }
                self.retryWorkItem = nil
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
    Unmanaged<MountAgentContext>.fromOpaque(context).takeUnretainedValue().trigger()
}

private func mountAgentDescriptionChanged(
    _ disk: DADisk,
    _ keys: CFArray,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else {
        return
    }
    Unmanaged<MountAgentContext>.fromOpaque(context).takeUnretainedValue().trigger()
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
