import Darwin
import Foundation

public enum MountLifecycleState: String, Codable, Sendable {
    case waitingForVolume
    case sleeping
    case reconciling
    case ready
    case blockedWrongVolume
    case blockedWrongBackend
    case failed
}

public struct MountConfiguration: Codable, Equatable, Sendable {
    /// 1: written by 0.3.3 and earlier, and by later versions until a list of components is
    /// saved. 2: has `components`. An older tool refuses a file it does not understand.
    public let schemaVersion: Int
    public let rootPath: String
    public let volumeUUID: String
    /// Where the root sits inside its volume ("" for the volume itself). With the UUID this
    /// finds the root again when the volume comes back under another name. Nil when the root
    /// is not below its volume's mount point, and in files written by 0.3.3 and earlier.
    public let volumeRelativePath: String?
    /// The installed components. Nil means the three that 0.3.3 always installed.
    public let components: [String]?
    /// The profile that was asked for last, for display only.
    public let profile: String?
    /// Non-default tool directories, relative to the verified root.
    var toolDirectories: [String: String]?
    /// Components that the user keeps on this Mac. Older versions ignore this list.
    public var pinned: [String]?
    /// Where the files of components that were switched off still are, relative to the root.
    var leftOnSSD: [String: String]?

    public static let supportedSchemaVersions = 1...2

    public init(
        schemaVersion: Int? = nil,
        rootPath: String,
        volumeUUID: String,
        volumeRelativePath: String? = nil,
        components: [String]? = nil,
        profile: String? = nil,
        toolDirectories: [String: String]? = nil
    ) {
        self.schemaVersion = schemaVersion ?? (components == nil ? 1 : 2)
        self.rootPath = rootPath
        self.volumeUUID = volumeUUID
        self.volumeRelativePath = volumeRelativePath
        self.components = components
        self.profile = profile
        self.toolDirectories = toolDirectories
    }

    func with(volumeRelativePath: String?) -> MountConfiguration {
        MountConfiguration(
            rootPath: rootPath, volumeUUID: volumeUUID, volumeRelativePath: volumeRelativePath,
            components: components, profile: profile, toolDirectories: toolDirectories
        ).with(pinned: pinned ?? []).with(leftOnSSD: leftOnSSD ?? [:])
    }

    func with(components: [String], profile: String?) -> MountConfiguration {
        MountConfiguration(
            rootPath: rootPath, volumeUUID: volumeUUID, volumeRelativePath: volumeRelativePath,
            components: components, profile: profile ?? self.profile,
            toolDirectories: toolDirectories?.filter { components.contains($0.key) }
        ).with(pinned: pinned ?? []).with(leftOnSSD: leftOnSSD ?? [:])
    }

    /// What is installed uses its files.
    func with(leftOnSSD paths: [String: String]) -> MountConfiguration {
        var copy = self
        let left = paths.filter { components?.contains($0.key) != true }
        copy.leftOnSSD = left.isEmpty ? nil : left
        return copy
    }

    /// What is installed is not pinned, whatever was asked for before.
    func with(pinned ids: [String]) -> MountConfiguration {
        var copy = self
        let kept = Set(ids).subtracting(components ?? [])
        copy.pinned = kept.isEmpty ? nil : kept.sorted()
        return copy
    }
}

public struct SleepReport: Codable, Equatable, Sendable {
    public let volumeUUID: String
    public let startedAt: Date
    public internal(set) var components: [String: String] = [:]
    public internal(set) var summary = "preparation incomplete, detach unconfirmed"
    public internal(set) var wake: String?
    public internal(set) var recoveredAt: Date?
}

public struct MountLifecycleSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let state: MountLifecycleState
    public let rootPath: String
    public let volumeUUID: String?
    public let mountedIDs: [String]
    public let lastTransitionAt: Date
    public let lastError: String?
    public internal(set) var lastSleep: SleepReport?
    public internal(set) var verifiedEjectionAt: Date?

    public init(
        schemaVersion: Int = 1,
        state: MountLifecycleState,
        rootPath: String,
        volumeUUID: String?,
        mountedIDs: [String],
        lastTransitionAt: Date = Date(),
        lastError: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.state = state
        self.rootPath = rootPath
        self.volumeUUID = volumeUUID
        self.mountedIDs = mountedIDs
        self.lastTransitionAt = lastTransitionAt
        self.lastError = lastError
    }
}

enum MountLifecycleFiles {
    /// This call runs inside `withLock`.
    @TaskLocal static var hasLock = false

    static func loadConfiguration(
        config: StorageConfig,
        fileManager: FileManager
    ) throws -> MountConfiguration? {
        try StorageTransfer.checkPath(config.applicationSupportDirectory, below: config.home)
        if let saved = try load(config.mountConfigurationPath) { return saved }
        // Saved by 0.3.2, under the old name. The next install or repair writes the new file.
        let old = LegacyInstall.configurationPath(config)
        try StorageTransfer.checkPath((old as NSString).deletingLastPathComponent, below: config.home)
        guard let saved = try load(old), LegacyInstall(config: config).isLive(saved) else { return nil }
        return saved
    }

    private static func load(_ path: String) throws -> MountConfiguration? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CommandError("cannot inspect mount configuration: \(path)", exitCode: 78)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw CommandError("expected a regular mount configuration file: \(path)", exitCode: 78)
        }
        let saved: MountConfiguration
        do {
            saved = try decoder.decode(MountConfiguration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            throw CommandError("cannot read \(path): \(error.localizedDescription)", exitCode: 78)
        }
        _ = try Components.installedIDs(saved: saved)
        return saved
    }

    static func write(
        configuration: MountConfiguration,
        config: StorageConfig,
        fileManager: FileManager
    ) throws {
        try StorageTransfer.checkPath(config.applicationSupportDirectory, below: config.home)
        try fileManager.createDirectory(
            atPath: config.applicationSupportDirectory,
            withIntermediateDirectories: true
        )
        try encoder.encode(configuration).write(
            to: URL(fileURLWithPath: config.mountConfigurationPath),
            options: .atomic
        )
    }

    static func loadSnapshot(
        config: StorageConfig,
        fileManager: FileManager
    ) -> MountLifecycleSnapshot? {
        guard fileManager.fileExists(atPath: config.mountStatePath) else {
            return nil
        }
        return try? decoder.decode(
            MountLifecycleSnapshot.self,
            from: Data(contentsOf: URL(fileURLWithPath: config.mountStatePath))
        )
    }

    static func write(
        snapshot: MountLifecycleSnapshot,
        config: StorageConfig,
        fileManager: FileManager
    ) throws {
        try StorageTransfer.checkPath(config.applicationSupportDirectory, below: config.home)
        try fileManager.createDirectory(
            atPath: config.applicationSupportDirectory,
            withIntermediateDirectories: true
        )
        try encoder.encode(snapshot).write(
            to: URL(fileURLWithPath: config.mountStatePath),
            options: .atomic
        )
    }

    /// Whoever changes mounts needs the lock alone. A flush, and a tool that only checks that
    /// everything is mounted, can share it: a flush takes minutes on a slow or busy disk.
    static func withLock<T>(
        config: StorageConfig,
        fileManager: FileManager,
        timeoutSeconds: TimeInterval = 180,
        shared: Bool = false,
        operation: () throws -> T
    ) throws -> T {
        try StorageTransfer.checkPath(config.applicationSupportDirectory, below: config.home)
        try fileManager.createDirectory(
            atPath: config.applicationSupportDirectory,
            withIntermediateDirectories: true
        )
        let descriptor = open(config.mountLockPath, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw CommandError("cannot open mount lifecycle lock: \(config.mountLockPath)", exitCode: 74)
        }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while flock(descriptor, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
            try PowerWindow.check()
            guard errno == EWOULDBLOCK, Date() < deadline else {
                throw CommandError(
                    "another macos-offload operation is still running, or the disk is still writing (lock: \(config.mountLockPath))",
                    exitCode: 75
                )
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        try PowerWindow.check()
        return try $hasLock.withValue(true, operation: operation)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
