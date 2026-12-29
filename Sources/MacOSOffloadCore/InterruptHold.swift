import Darwin
import Foundation

/// Delays Ctrl-C, a closed terminal and a termination request over a step that must not stop
/// halfway, such as replacing the running agent. They take effect at `release`.
final class InterruptHold {
    private static let signals = [SIGINT, SIGTERM, SIGHUP]
    // Signal handling belongs to the whole process, so all holds share one state.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var holds = 0
    nonisolated(unsafe) private static var previous: [(signal: Int32, action: sigaction)] = []
    nonisolated(unsafe) private static var queue: Int32 = -1
    nonisolated(unsafe) private static var arrived: Set<Int32> = []
    private var active = false

    /// Somebody asked us to stop, and that waits for `release`.
    static var isPending: Bool {
        lock.withLock {
            collect()
            return !arrived.isEmpty
        }
    }

    /// Reading the kqueue empties it, so what it had is kept here.
    private static func collect() {
        guard queue >= 0 else { return }
        var events = signals.map { _ in Darwin.kevent() }
        var now = timespec()
        let count = kevent(queue, nil, 0, &events, Int32(events.count), &now)
        arrived.formUnion(events.prefix(Int(max(0, count))).map { Int32($0.ident) })
    }

    func begin() {
        guard !active else { return }
        active = true
        Self.lock.withLock {
            Self.holds += 1
            guard Self.holds == 1 else { return }
            Self.queue = kqueue()
            guard Self.queue >= 0 else { return }
            for signal in Self.signals {
                var event = kevent(ident: UInt(signal), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
                var old = sigaction()
                guard sigaction(signal, nil, &old) == 0,
                      // The caller, nohup for example, does not want this signal at all.
                      unsafeBitCast(old.__sigaction_u.__sa_handler, to: Int.self) != unsafeBitCast(SIG_IGN, to: Int.self),
                      kevent(Self.queue, &event, 1, nil, 0, nil) == 0 else { continue }
                // The kqueue remembers the signal. An empty handler, unlike SIG_IGN, is not
                // inherited by the tools that run meanwhile.
                var hold = sigaction()
                hold.__sigaction_u.__sa_handler = { _ in }
                hold.sa_flags = SA_RESTART
                if sigaction(signal, &hold, nil) == 0 { Self.previous.append((signal, old)) }
            }
        }
    }

    func release() {
        guard active else { return }
        active = false
        let late: Set<Int32> = Self.lock.withLock {
            Self.holds -= 1
            guard Self.holds == 0, Self.queue >= 0 else { return [] }
            for (signal, action) in Self.previous {
                var action = action
                sigaction(signal, &action, nil)
            }
            Self.previous = []
            Self.collect()
            close(Self.queue)
            Self.queue = -1
            defer { Self.arrived = [] }
            return Self.arrived
        }
        for signal in late { kill(getpid(), signal) }
    }

    /// For tests that install their own handler: no hold may save or restore handlers meanwhile.
    static func whenIdle(_ work: () -> Void) {
        while !lock.withLock({ if holds == 0 { work() }; return holds == 0 }) { usleep(1_000) }
    }
}
