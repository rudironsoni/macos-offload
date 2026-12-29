import Darwin
import Foundation

/// Forces everything written to a volume onto its storage.
public protocol VolumeSyncing: Sendable {
    func sync(mountPoint: String) throws
}

public struct SystemVolumeSyncer: VolumeSyncing {
    public init() {}

    public func sync(mountPoint: String) throws {
        let descriptor = open(mountPoint, O_RDONLY)
        guard descriptor >= 0 else {
            throw CommandError("cannot open \(mountPoint) to flush it: \(String(cString: strerror(errno)))", exitCode: 74)
        }
        defer { close(descriptor) }
        // Full sync: asks the drive itself to write its cache, and waits for it.
        let result = fsync_volume_np(descriptor, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT)
        guard result == 0 else {
            throw CommandError("cannot flush \(mountPoint): \(Self.reason(result))", exitCode: 74)
        }
    }

    /// The call returns the error itself and does not set errno.
    static func reason(_ result: Int32) -> String { String(cString: strerror(result > 0 ? result : errno)) }
}

public struct FlushOutcome: Equatable, Sendable {
    public let path: String
    public let error: String?
}

/// A flush has the volume open and cannot be stopped, not even by its caller. macOS refuses to
/// eject a disk that this process has open.
final class FlushesInProgress: @unchecked Sendable {
    static let shared = FlushesInProgress()
    private let lock = NSLock()
    private var running = 0

    var count: Int { lock.withLock { running } }

    func during<T>(_ flush: () throws -> T) rethrows -> T {
        lock.withLock { running += 1 }
        defer { lock.withLock { running -= 1 } }
        return try flush()
    }
}

/// Writes inside a mounted sparsebundle stay in memory for a while. If the disk is pulled in
/// that window they are lost, even after fsync. One full sync makes everything before it safe,
/// so the agent flushes every mounted image every second.
public struct MountFlusher: Sendable {
    private let state: MountStateReading
    private let syncer: VolumeSyncing
    let inProgress: FlushesInProgress

    public init(state: MountStateReading = SystemMountState(), syncer: VolumeSyncing = SystemVolumeSyncer()) {
        self.init(state: state, syncer: syncer, inProgress: .shared)
    }

    init(state: MountStateReading, syncer: VolumeSyncing, inProgress: FlushesInProgress) {
        self.state = state
        self.syncer = syncer
        self.inProgress = inProgress
    }

    /// Flushes each managed mount that is really mounted from its image, then the external
    /// volume that holds the images. Never touches a bare folder or a mount whose image is gone.
    /// Looks at every mount of this version, because what is mounted needs this also when the saved
    /// list is lost.
    public func flush(config: StorageConfig, fileManager: FileManager = .default) throws -> [FlushOutcome] {
        let mounts = try state.mounts()
        let attachments = try state.attachments()
        var outcomes: [FlushOutcome] = []

        for managedMount in Components.mounts(ids: Components.all.map(\.id), config: config) {
            guard !managedMount.readOnlyRuntime, mounts.entry(at: managedMount.mountPoint) != nil,
                  attachments.show(managedMount, probe: SystemMountProbe()),
                  fileManager.fileExists(atPath: managedMount.imagePath) else {
                continue
            }
            try PowerWindow.check()
            outcomes.append(sync(managedMount.mountPoint))
        }

        if !outcomes.isEmpty, fileManager.fileExists(atPath: config.root) {
            try PowerWindow.check()
            outcomes.append(sync(config.root))
        }
        return outcomes
    }

    func sync(_ path: String) -> FlushOutcome {
        do {
            try inProgress.during { try syncer.sync(mountPoint: path) }
            return FlushOutcome(path: path, error: nil)
        } catch {
            return FlushOutcome(path: path, error: (error as? CommandError)?.message ?? error.localizedDescription)
        }
    }
}
