import Darwin
import Foundation

/// The one lock of everything that attaches or detaches images. macOS frees it when the process
/// ends, so a crash leaves nothing to repair. Use `MountLifecycleFiles.withLock` for one closure.
/// Never call that while this process holds the lock: it would wait for itself.
final class LifecycleLock: @unchecked Sendable {
    private let config: StorageConfig
    private let fileManager: FileManager
    private let state = NSLock()
    private var descriptor: Int32?

    init(config: StorageConfig, fileManager: FileManager = .default) {
        self.config = config
        self.fileManager = fileManager
    }

    deinit { release() }

    func acquire(timeoutSeconds: TimeInterval = 180, shared: Bool = false) throws {
        guard state.withLock({ descriptor == nil }) else {
            throw CommandError("this process already holds the lock: \(config.mountLockPath)", exitCode: 75)
        }
        try StorageTransfer.checkPath(config.applicationSupportDirectory, below: config.home)
        try fileManager.createDirectory(
            atPath: config.applicationSupportDirectory,
            withIntermediateDirectories: true
        )
        let opened = open(config.mountLockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard opened >= 0 else {
            throw CommandError("cannot open mount lifecycle lock: \(config.mountLockPath)", exitCode: 74)
        }
        do {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while flock(opened, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
                let code = errno
                try PowerWindow.check()
                guard code == EWOULDBLOCK, Date() < deadline else {
                    throw CommandError(
                        "another macos-offload operation is still running, or the disk is still writing (lock: \(config.mountLockPath))",
                        exitCode: 75
                    )
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            try PowerWindow.check()
        } catch {
            Self.free(opened)
            throw error
        }
        state.withLock { descriptor = opened }
    }

    func release() {
        let held = state.withLock {
            defer { descriptor = nil }
            return descriptor
        }
        if let held { Self.free(held) }
    }

    /// A child process that another thread starts has a copy of the descriptor until its exec, and a
    /// close alone would leave the lock with that copy.
    private static func free(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    /// Work that knows that the lock is held. The caller holds it.
    func run<T>(_ operation: () throws -> T) throws -> T {
        try MountLifecycleFiles.$hasLock.withValue(true, operation: operation)
    }
}
