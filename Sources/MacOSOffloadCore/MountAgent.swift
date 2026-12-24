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

        let effectiveRoot = EffectiveRootCache()
        let context = MountAgentContext(actions: actions, config: config, effectiveRoot: effectiveRoot, flusher: flusher)
        let flushTimer = startFlushTimer(config: config, effectiveRoot: effectiveRoot)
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
    /// Runs on its own queue so that a slow reconcile never delays a flush.
    private func startFlushTimer(config: StorageConfig, effectiveRoot: EffectiveRootCache) -> DispatchSourceTimer? {
        guard flushInterval > 0 else {
            return nil
        }
        let logger = Logger(subsystem: "io.github.rudironsoni.macos-offload", category: "mount-flush")
        let state = FlushLogState()
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "io.github.rudironsoni.macos-offload.mount-flush", qos: .utility)
        )
        timer.schedule(deadline: .now() + flushInterval, repeating: flushInterval, leeway: .seconds(1))
        timer.setEventHandler { [flusher, actions] in
            let failure: String?
            do {
                // Where the volume is mounted is looked up once per reconcile, not on every tick.
                let current = effectiveRoot.value { actions.effectiveConfig(config) }
                failure = try flusher.flush(config: current)
                    .compactMap { outcome in outcome.error.map { "\(outcome.path): \($0)" } }
                    .first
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

final class MountAgentContext: @unchecked Sendable {
    // The power connection is used only on the main run loop. All lifecycle
    // transitions and retry state below are confined to the serial queue.
    fileprivate var connection: io_connect_t = 0
    private let lifecycle: AgentLifecycle
    private let actions: MountActions
    private let config: StorageConfig
    private let queue = DispatchQueue(label: "io.github.rudironsoni.macos-offload.mount-agent")
    private let logger = Logger(
        subsystem: "io.github.rudironsoni.macos-offload",
        category: "mount-agent"
    )
    private let eventLock = NSLock()
    private var eventQueued = false
    private var retryWorkItem: DispatchWorkItem?
    private var retryDelay: TimeInterval = 1
    private var lastLoggedError: String?

    private let effectiveRoot: EffectiveRootCache

    init(actions: MountActions, config: StorageConfig, effectiveRoot: EffectiveRootCache, flusher: MountFlusher) {
        lifecycle = AgentLifecycle(config: config, actions: actions, flusher: flusher)
        self.actions = actions
        self.config = config
        self.effectiveRoot = effectiveRoot
    }

    func trigger() {
        // Many Disk Arbitration callbacks can describe one disk. Keep at most
        // one follow-up queued while a reconcile is running.
        guard eventLock.withLock({
            if eventQueued { return false }
            eventQueued = true
            return true
        }) else { return }
        queue.async { [self] in
            eventLock.withLock { eventQueued = false }
            guard !lifecycle.sleeping else { return }
            retryWorkItem?.cancel()
            retryWorkItem = nil
            reconcile()
        }
    }

    func startLifecycleTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, !lifecycle.sleeping, retryWorkItem == nil else { return }
            do { try lifecycle.poll() }
            catch { trigger() }
        }
        timer.resume()
        return timer
    }

    func powerEvent(_ message: UInt32, acknowledge: () -> Void) {
        // IOMessage.h uses iokit_common_msg macros that Swift cannot import.
        switch message {
        case 0xe0000270: // kIOMessageCanSystemSleep
            acknowledge()
        case 0xe0000280: // kIOMessageSystemWillSleep
            defer { acknowledge() }
            let done = DispatchSemaphore(value: 0)
            let deadline = ContinuousClock.now + .seconds(15)
            queue.async { [self] in
                defer { done.signal() }
                retryWorkItem?.cancel()
                retryWorkItem = nil
                effectiveRoot.invalidate()
                do { try lifecycle.sleep(deadline: deadline) }
                catch { logger.error("sleep preparation failed: \(String(describing: error), privacy: .public)") }
            }
            if done.wait(timeout: .now() + 15) == .timedOut {
                logger.warning("sleep preparation exceeded 15 seconds")
            }
        case 0xe0000300: // kIOMessageSystemHasPoweredOn, after drivers have resumed
            queue.async { [self] in reconcile(waking: true) }
        default:
            break
        }
    }

    private func reconcile(waking: Bool = false) {
        // Whatever happens next, the volume may have moved.
        effectiveRoot.invalidate()
        defer { effectiveRoot.invalidate() }
        do {
            if waking { try lifecycle.wake() } else { try lifecycle.reconcile() }
            retryDelay = 1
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
            // Retry only while the volume is there. It may be mounted under another name, so
            // ask where it is instead of testing the configured path.
            guard FileManager.default.fileExists(atPath: actions.effectiveConfig(config).root) else {
                retryDelay = 1
                return
            }
            let delay = retryDelay
            retryDelay = min(retryDelay * 2, 30)
            let workItem = DispatchWorkItem { [weak self] in
                self?.trigger()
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
    context.powerEvent(message) {
        IOAllowPowerChange(context.connection, Int(bitPattern: argument))
    }
}
