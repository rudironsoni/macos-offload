import Foundation

public enum LaunchdScope: String, Sendable {
    case user
    case system
    case all
}

public enum MountScope: String, Codable, Sendable {
    case user
    case system
}

public enum MountPreparation: String, Codable, Sendable {
    case standard
    case coreSimulatorImages
}

public struct ManagedMount: Codable, Equatable, Sendable {
    public let id: String
    public let scope: MountScope
    public let imagePath: String
    public let mountPoint: String
    public let volumeName: String
    public let defaultSize: String
    public let requiredOwner: String
    public let requiredMode: String
    public let preparation: MountPreparation
    /// The image, as macOS may still list it after the disk got another name.
    var earlierImagePaths: [String]?

    public init(
        id: String,
        scope: MountScope,
        imagePath: String,
        mountPoint: String,
        volumeName: String,
        defaultSize: String,
        requiredOwner: String,
        requiredMode: String,
        preparation: MountPreparation = .standard
    ) {
        self.id = id
        self.scope = scope
        self.imagePath = imagePath
        self.mountPoint = mountPoint
        self.volumeName = volumeName
        self.defaultSize = defaultSize
        self.requiredOwner = requiredOwner
        self.requiredMode = requiredMode
        self.preparation = preparation
    }
}

public enum ManagedMounts {
    public static func all(config: StorageConfig) -> [ManagedMount] {
        user(config: config)
    }

    public static func matching(scope: LaunchdScope, config: StorageConfig, fileManager: FileManager = .default) throws -> [ManagedMount] {
        switch scope {
        case .user, .all:
            return try installed(config: config, fileManager: fileManager)
        case .system:
            return []
        }
    }

    /// Every mount of the default profile: what a first install makes.
    public static func user(config: StorageConfig) -> [ManagedMount] {
        Components.all.filter { $0.tier == .standard }.flatMap { $0.mounts(config: config) }
    }

    /// The three mounts of 0.3.3 and earlier.
    public static func classic(config: StorageConfig) -> [ManagedMount] {
        Components.mounts(ids: Components.classicIDs, config: config)
    }

    /// Every mount this version can make, whatever is installed.
    public static func catalogue(config: StorageConfig) -> [ManagedMount] {
        Components.all.flatMap { $0.mounts(config: config) }
    }

    /// Legacy installs can have no saved list. Never guess when the file is unusable.
    public static func installed(config: StorageConfig, fileManager: FileManager = .default) throws -> [ManagedMount] {
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
        let ids = try Components.installedIDs(saved: saved)
        return Components.mounts(ids: ids, config: config)
    }

    @available(*, deprecated, message: "System-owned CoreSimulator mounts are retired. Use legacySystem(config:) only for cleanup.")
    public static func system(config: StorageConfig) -> [ManagedMount] {
        legacySystem(config: config)
    }

    public static func legacySystem(config: StorageConfig) -> [ManagedMount] {
        [
            ManagedMount(
                id: "caches",
                scope: .system,
                imagePath: config.cacheImage,
                mountPoint: config.cacheMount,
                volumeName: "XcodeSimulatorCaches",
                defaultSize: "100g",
                requiredOwner: "root:wheel",
                requiredMode: "0755"
            ),
            ManagedMount(
                id: "images",
                scope: .system,
                imagePath: config.mountImagesImage,
                mountPoint: config.mountImagesMount,
                volumeName: "XcodeSimulatorImages",
                defaultSize: "150g",
                requiredOwner: "root:wheel",
                requiredMode: "0755",
                preparation: .coreSimulatorImages
            ),
            ManagedMount(
                id: "volumes",
                scope: .system,
                imagePath: config.mountVolumesImage,
                mountPoint: config.mountVolumesMount,
                volumeName: "XcodeSimulatorVolumes",
                defaultSize: "50g",
                requiredOwner: "root:wheel",
                requiredMode: "0755"
            ),
            ManagedMount(
                id: "xcode-apps",
                scope: .system,
                imagePath: config.mountXcodeAppsImage,
                mountPoint: config.mountXcodeAppsMount,
                volumeName: "XcodeApps",
                defaultSize: "500g",
                requiredOwner: "root:wheel",
                requiredMode: "0755"
            )
        ]
    }
}
