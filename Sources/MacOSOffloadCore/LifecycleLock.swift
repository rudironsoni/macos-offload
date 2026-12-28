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
    private var isShared = false

    /// A longer wait says once who has the lock.
    @TaskLocal static var patience: TimeInterval = 2
    @TaskLocal static var say: @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

    /// Paths of the locks that this process holds, one entry for each holder.
    private static let held = HeldPaths()

    static func isHeldHere(_ config: StorageConfig) -> Bool { held.contains(config.mountLockPath) }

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
            var notice: Date? = Date().addingTimeInterval(Self.patience)
            while flock(opened, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
                let code = errno
                try PowerWindow.check()
                guard code == EWOULDBLOCK, Date() < deadline else {
                    throw CommandError(
                        "another macos-offload operation is still running, or the disk is still writing (lock: \(config.mountLockPath))",
                        exitCode: 75
                    )
                }
                if let due = notice, Date() >= due {
                    notice = nil
                    Self.say("Waiting for \(Self.holder(opened) ?? "another macos-offload operation") to finish...")
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            try PowerWindow.check()
        } catch {
            Self.free(opened)
            throw error
        }
        if !shared { Self.write("\(getpid()) \(Self.name(CommandLine.arguments))", to: opened) }
        Self.held.add(config.mountLockPath)
        state.withLock {
            descriptor = opened
            isShared = shared
        }
    }

    func release() {
        let held = state.withLock {
            defer { descriptor = nil }
            return descriptor
        }
        guard let held else { return }
        if !isShared { Self.write("", to: held) }
        Self.held.remove(config.mountLockPath)
        Self.free(held)
    }

    /// The command without its options: paths are nobody's business.
    static func name(_ arguments: [String]) -> String {
        let words = arguments.dropFirst().prefix(2).prefix { word in
            word.first?.isLetter == true && word.allSatisfy { $0.isLetter || $0 == "-" }
        }
        let program = (arguments.first as NSString?)?.lastPathComponent ?? "macos-offload"
        return ([program] + words).joined(separator: " ")
    }

    private static func write(_ note: String, to descriptor: Int32) {
        // Only a help for the message, so a full disk is no error.
        ftruncate(descriptor, 0)
        pwrite(descriptor, note, note.utf8.count, 0)
    }

    /// Nil for a shared holder, and for a note that a crash left behind.
    private static func holder(_ descriptor: Int32) -> String? {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = pread(descriptor, &bytes, bytes.count, 0)
        guard count > 0 else { return nil }
        let parts = String(decoding: bytes.prefix(count), as: UTF8.self).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return "\(parts[1]) (PID \(pid))"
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

private final class HeldPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String: Int] = [:]

    func contains(_ path: String) -> Bool { lock.withLock { paths[path, default: 0] > 0 } }
    func add(_ path: String) { lock.withLock { paths[path, default: 0] += 1 } }
    func remove(_ path: String) { lock.withLock { paths[path, default: 1] -= 1 } }
}
