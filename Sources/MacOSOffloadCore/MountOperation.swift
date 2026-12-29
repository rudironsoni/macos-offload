import Darwin
import Foundation

/// A write-ahead record in the internal home. Derive staging paths from trusted
/// mount definitions, never from arbitrary filenames in the record.
struct MountOperation: Codable {
    enum Kind: String, Codable { case install, uninstall, restore, compact }
    let kind: Kind
    let token: UUID
    let root: String
    let volumeUUID: String
    let previous: MountConfiguration?
    let agent: Data?
    /// The agent file this operation writes. Recovery may replace it with `agent`.
    let replacementAgent: Data?
    /// Whether the agent ran before this operation stopped or started it. Nil while the
    /// operation has left launchd alone.
    var agentWasLoaded: Bool?
    let priorMounts: [String]
    let ids: [String]
    var staged: [String: UInt64] = [:]
    var completed: [String] = []
    /// What each image can hold, from before a compact made it small.
    var sizes: [String: ImageSize]?
    /// The inode of each image of a compact. An image that was put there later is not ours to resize.
    var images: [String: UInt64]?

    init(kind: Kind, config: StorageConfig, uuid: String, previous: MountConfiguration?,
         mounts: [ManagedMount], table: [MountEntry], components: [String]? = nil,
         replacementAgent: Data? = nil) throws {
        self.kind = kind
        self.token = UUID()
        self.root = config.root
        self.volumeUUID = uuid
        self.previous = previous
        self.replacementAgent = replacementAgent
        self.ids = components ?? mounts.map(\.id)
        self.priorMounts = mounts.filter { table.entry(at: $0.mountPoint) != nil }.map(\.id)
        self.images = kind != .compact ? nil : Dictionary(uniqueKeysWithValues: try mounts.compactMap { mount in
            try StorageTransfer.info(mount.imagePath).map { (mount.id, UInt64($0.st_ino)) }
        })
        try StorageTransfer.checkPath(config.home + "/Library/LaunchAgents", below: config.home)
        let path = config.mountUserLaunchAgentPath
        if let node = try StorageTransfer.info(path) {
            guard node.st_mode & S_IFMT == S_IFREG else { throw CommandError("invalid agent file: \(path)") }
            self.agent = try Data(contentsOf: URL(fileURLWithPath: path))
        } else {
            self.agent = nil
        }
    }

    static func path(_ config: StorageConfig) -> String {
        config.applicationSupportDirectory + "/mount-operation.json"
    }

    static func requireClear(_ config: StorageConfig) throws {
        guard try StorageTransfer.info(path(config)) == nil else {
            // Only who has the lock can tell that the operation does not run any more.
            guard MountLifecycleFiles.hasLock else {
                return try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 1, shared: true) {
                    try requireClear(config)
                }
            }
            throw CommandError("an operation was interrupted, and its folders stay locked (unfinished operation at \(path(config))). "
                + "Run macos-offload mounts recover --root \(config.root.shellQuoted) --home \(config.home.shellQuoted). Add --dry-run to see the plan first", exitCode: 75)
        }
    }

    /// The disk of this operation, as it was then.
    var identity: MountConfiguration { previous ?? MountConfiguration(rootPath: root, volumeUUID: volumeUUID) }

    /// `relocatedRoot` finds where that disk is now, after it got another name.
    static func load(_ config: StorageConfig, relocatedRoot: (MountConfiguration) throws -> String? = { _ in nil }) throws -> Self {
        guard let node = try StorageTransfer.info(path(config)), node.st_mode & S_IFMT == S_IFREG else {
            throw CommandError("no regular recovery journal for \(config.home)", exitCode: 78)
        }
        let record = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path(config))))
        let known = Set(Components.all.map(\.id))
        var isRoot = PathMatching.same(record.root, config.root) || PathMatching.same(record.identity.rootPath, config.root)
        if !isRoot, let root = try relocatedRoot(record.identity) { isRoot = PathMatching.same(root, config.root) }
        guard isRoot, !record.ids.isEmpty,
              Set(record.priorMounts).isSubset(of: record.ids), Set(record.completed).isSubset(of: record.ids),
              Set(record.ids).isSubset(of: known), Set(record.staged.keys).isSubset(of: record.ids),
              (record.kind == .compact) == (record.sizes != nil), (record.sizes != nil) == (record.images != nil),
              Set((record.sizes ?? [:]).keys).isSubset(of: record.ids),
              record.previous?.volumeUUID == nil || record.previous?.volumeUUID == record.volumeUUID else {
            throw CommandError("invalid journal or incorrect root: \(path(config))", exitCode: 78)
        }
        if let saved = record.previous { _ = try Components.installedIDs(saved: saved) }
        return record
    }

    func stage(_ mount: ManagedMount) -> String { mount.mountPoint + ".offload-" + token.uuidString }

    func backup(_ mount: ManagedMount, config: StorageConfig) -> String {
        config.mountUserBackupRoot + "/" + token.uuidString + "/" + mount.id
    }

    mutating func record(_ id: String, config: StorageConfig) throws {
        // First on the disk. Who goes on after a stop must not find less than what we act on.
        var next = self
        next.completed.append(id)
        try next.save(config)
        self = next
    }

    func save(_ config: StorageConfig) throws {
        try MountLifecycleFiles.writeDurably(JSONEncoder().encode(self), to: Self.path(config))
    }

    /// The journal goes last: what the operation wrote or removed next to it is on the disk first.
    func finish(_ config: StorageConfig) throws {
        try MountLifecycleFiles.syncFolder(of: Self.path(config))
        guard unlink(Self.path(config)) == 0 else { throw CommandError("cannot clear operation journal: \(Self.path(config))") }
    }
}
