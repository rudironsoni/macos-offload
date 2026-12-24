import Darwin
import Foundation

/// A full external volume is a trap. Seen on a disposable image: macOS ejects the sparsebundle
/// that is being written, whatever was not flushed is lost, and deleting files inside an image
/// needs room on the volume that holds it. The reserve is a preallocated file on that volume.
/// Releasing it gives back enough room to mount again and clean up.
public struct SpaceReserve: Sendable {
    public static let defaultBytes: Int64 = 2 * 1024 * 1024 * 1024
    public static let warnBelowBytes: Int64 = 5 * 1024 * 1024 * 1024
    public static let failBelowBytes: Int64 = 1024 * 1024 * 1024

    private let freeBytes: @Sendable (String) throws -> Int64

    public init(freeBytes: @escaping @Sendable (String) throws -> Int64 = SpaceReserve.volumeFreeBytes) {
        self.freeBytes = freeBytes
    }

    public static func volumeFreeBytes(at path: String) throws -> Int64 {
        var info = statfs()
        guard statfs(path, &info) == 0 else {
            throw CommandError("cannot read free space of \(path): \(String(cString: strerror(errno)))", exitCode: 74)
        }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    private func reserveFile(_ config: StorageConfig) throws -> stat? {
        try StorageTransfer.checkPath(config.xcodeRoot, below: config.root)
        guard let node = try StorageTransfer.info(config.spaceReservePath) else { return nil }
        guard node.st_mode & S_IFMT == S_IFREG, node.st_nlink == 1,
              let root = try StorageTransfer.info(config.root), root.st_mode & S_IFMT == S_IFDIR,
              root.st_dev == node.st_dev else {
            throw CommandError("refusing unexpected reserve file at \(config.spaceReservePath)", exitCode: 78)
        }
        return node
    }

    private func releaseFile(_ path: String) throws {
        guard unlink(path) == 0 else {
            throw CommandError("cannot release reserve at \(path): \(String(cString: strerror(errno)))")
        }
    }

    /// Creates the reserve when it is missing. Skips, with a note, when the volume does not have
    /// room for it plus the same amount again; never fails an install over it.
    public func ensure(config: StorageConfig, bytes: Int64 = SpaceReserve.defaultBytes, dryRun: Bool, fileManager: FileManager = .default) throws -> [String] {
        let path = config.spaceReservePath
        if let file = try reserveFile(config) {
            if file.st_size > 0 {
                return []
            }
            // An empty file reserves nothing: it is the leftover of an interrupted run.
            if !dryRun {
                try releaseFile(path)
            }
        }
        if dryRun {
            return ["reserve \(Self.describe(bytes)) at \(path.shellQuoted)"]
        }
        let available = try freeBytes(config.root)
        guard available >= bytes * 2 else {
            return ["skipped the free-space reserve: only \(Self.describe(available)) free on \(config.root.shellQuoted)"]
        }
        try fileManager.createDirectory(atPath: config.xcodeRoot, withIntermediateDirectories: true)
        try Self.preallocate(path: path, bytes: bytes)
        return ["reserve \(Self.describe(bytes)) at \(path.shellQuoted)"]
    }

    public func release(config: StorageConfig, dryRun: Bool, fileManager: FileManager = .default) throws -> [String] {
        let path = config.spaceReservePath
        guard try reserveFile(config) != nil else {
            return ["no free-space reserve at \(path.shellQuoted)"]
        }
        if !dryRun {
            try releaseFile(path)
        }
        return ["release the free-space reserve at \(path.shellQuoted)"]
    }

    public func check(config: StorageConfig, fileManager: FileManager = .default) -> DoctorCheck {
        let label = "External volume has free space"
        guard fileManager.fileExists(atPath: config.root) else {
            return DoctorCheck(.warn, label, detail: "\(config.root) is not available")
        }
        let available: Int64
        do {
            available = try freeBytes(config.root)
        } catch {
            return DoctorCheck(.fail, label, detail: (error as? CommandError)?.message ?? error.localizedDescription)
        }
        let hasReserve = fileManager.fileExists(atPath: config.spaceReservePath)
        let advice = hasReserve
            ? "free space, or run: macos-offload mounts reserve --release"
            : "free space on the external volume (there is no reserve file to release)"
        if available < Self.failBelowBytes {
            return DoctorCheck(.fail, label, detail: "\(Self.describe(available)) free. When the volume fills up, macOS ejects the image being written, unsaved data is lost, and deleting files inside the images can fail. To recover: \(advice), then run: macos-offload mounts repair")
        }
        if available < Self.warnBelowBytes {
            return DoctorCheck(.warn, label, detail: "\(Self.describe(available)) free. To avoid a full volume: \(advice)")
        }
        return DoctorCheck(.pass, label, detail: "\(Self.describe(available)) free\(hasReserve ? ", reserve in place" : ", no reserve")")
    }

    static func preallocate(path: String, bytes: Int64) throws {
        let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else {
            throw CommandError("cannot create \(path): \(String(cString: strerror(errno)))", exitCode: 73)
        }
        var succeeded = false
        defer {
            close(descriptor)
            if !succeeded {
                unlink(path)
            }
        }
        // Real blocks, not a sparse file: the point is that the space is taken.
        var store = fstore_t(
            fst_flags: UInt32(F_ALLOCATEALL),
            fst_posmode: F_PEOFPOSMODE,
            fst_offset: 0,
            fst_length: off_t(bytes),
            fst_bytesalloc: 0
        )
        guard fcntl(descriptor, F_PREALLOCATE, &store) != -1 else {
            throw CommandError("cannot reserve \(describe(bytes)) at \(path): \(String(cString: strerror(errno)))", exitCode: 73)
        }
        guard ftruncate(descriptor, off_t(bytes)) == 0 else {
            throw CommandError("cannot size \(path): \(String(cString: strerror(errno)))", exitCode: 73)
        }
        succeeded = true
    }

    /// Parses a reserve size given in megabytes. Nil means the default size.
    public static func bytes(fromMegabytes value: String?) throws -> Int64 {
        guard let value else {
            return defaultBytes
        }
        guard let megabytes = Int64(value), megabytes >= 16, megabytes <= 1024 * 1024 else {
            throw CommandError("expected a reserve size in MB between 16 and 1048576, got: \(value)", exitCode: 64)
        }
        return megabytes * 1024 * 1024
    }

    static func describe(_ bytes: Int64) -> String {
        let gib = Double(bytes) / 1_073_741_824
        return gib >= 1 ? String(format: "%.1f GB", gib) : String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }
}
