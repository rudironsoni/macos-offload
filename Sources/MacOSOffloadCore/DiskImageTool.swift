import Darwin
import Foundation

/// What an image can hold, and how to put it back.
struct ImageSize: Codable, Equatable {
    let bytes: Int64
    /// The unit that `hdiutil resize` takes. Nil when diskutil resizes.
    let sectors: Int64?
}

/// The only place that builds disk image commands. Requires support for unformatted
/// diskutil images, falling back to hdiutil on older systems.
public struct DiskImageTool: Sendable {
    public enum Backend: Sendable {
        case diskutil
        case hdiutil
    }

    private let runner: CommandRunning
    private let cache = BackendCache()
    private let now: @Sendable () -> TimeInterval
    /// Seconds before another try to create an image.
    private let createPause: TimeInterval

    public init(runner: CommandRunning) {
        self.init(runner: runner, now: { ProcessInfo.processInfo.systemUptime })
    }

    init(runner: CommandRunning, now: @escaping @Sendable () -> TimeInterval, createPause: TimeInterval = 2) {
        self.runner = runner
        self.createPause = createPause
        self.now = now
    }

    /// While macOS shows a password window for any disk image, `diskutil image` answers nobody and
    /// hdiutil still works. So a good answer counts for one round of mounts and not for the life of
    /// the agent. Without the feature the answer never changes.
    public var backend: Backend {
        cache.value(now: now()) {
            // macOS 15 recognizes "image" but lacks --fs None. Check the option
            // before creating anything so the plan and all operations use one backend.
            guard let help = try? runner.run("/usr/sbin/diskutil", arguments: ["image", "create", "blank", "--help"],
                                             environment: [:], timeoutSeconds: 10),
                  help.exitCode != Self.timedOut else { return (.hdiutil, Self.retryAfter) }
            let options = (help.stdout + "\n" + help.stderr).split { $0.isWhitespace || $0 == "[" || $0 == "]" }
            return help.succeeded && options.contains("--fs") ? (.diskutil, Self.trustedFor) : (.hdiutil, .infinity)
        }
    }

    static let timedOut: Int32 = 124
    private static let trustedFor: TimeInterval = 10
    private static let retryAfter: TimeInterval = 300

    // MARK: size

    /// The size that the image has now. Resizing it to this is harmless.
    func size(imagePath: String) throws -> ImageSize {
        let bytes = try Self.capacity(of: imagePath)
        guard backend == .hdiutil else { return ImageSize(bytes: bytes, sectors: nil) }
        // hdiutil sizes the partition, and `-size` with the bytes of the image would make it grow.
        let result = try run(["/usr/bin/hdiutil", "resize", "-limits", "-plist", imagePath])
        let limits = try PropertyListDecoder().decode(Limits.self, from: Data(result.stdout.utf8))
        return ImageSize(bytes: bytes, sectors: limits.parts?.first { $0.resizes == true }?.length ?? limits.length)
    }

    private struct Limits: Decodable {
        struct Part: Decodable {
            let length: Int64
            let resizes: Bool?
            enum CodingKeys: String, CodingKey { case length = "content-length", resizes = "can-trigger-image-resize" }
        }
        let length: Int64
        let parts: [Part]?
        enum CodingKeys: String, CodingKey { case length = "content-length", parts = "subcontent-list" }
    }

    /// The bytes that a sparsebundle says it can hold.
    static func capacity(of imagePath: String) throws -> Int64 {
        struct Info: Decodable { let size: Int64 }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: imagePath + "/Info.plist"))
            return try PropertyListDecoder().decode(Info.self, from: data).size
        } catch {
            throw CommandError("cannot read the size of \(imagePath): \(error.localizedDescription)", exitCode: 78)
        }
    }

    /// As small as its files allow. The same tool as for the saved size, whatever is installed now.
    static func shrinkCommand(imagePath: String, from size: ImageSize) -> [String] {
        size.sectors == nil ? ["/usr/sbin/diskutil", "image", "resize", "--size", "min", imagePath]
            : ["/usr/bin/hdiutil", "resize", "-sectors", "min", imagePath]
    }

    static func growCommand(imagePath: String, to size: ImageSize) -> [String] {
        size.sectors.map { ["/usr/bin/hdiutil", "resize", "-sectors", "\($0)", imagePath] }
            ?? ["/usr/sbin/diskutil", "image", "resize", "--size", "\(size.bytes)", imagePath]
    }

    // Compact only gives back whole bands without any file system data, so shrink the image first.
    static func compactCommand(imagePath: String) -> [String] {
        ["/usr/bin/hdiutil", "compact", imagePath]
    }

    // MARK: attach / eject

    /// Without `owners` every file belongs to the user who looks at it, also one that only root can read.
    public func attachCommand(imagePath: String, mountPoint: String, readOnly: Bool = false, owners: Bool = true) -> [String] {
        switch backend {
        case .diskutil:
            ["/usr/sbin/diskutil", "image", "attach", "--mountPoint", mountPoint, "--nobrowse", "--mountOptions", owners ? "owners" : "noowners"]
                + (readOnly ? ["--readOnly"] : []) + [imagePath]
        case .hdiutil:
            ["/usr/bin/hdiutil", "attach", imagePath, "-mountpoint", mountPoint, "-nobrowse", "-owners", owners ? "on" : "off"]
                + (readOnly ? ["-readonly"] : [])
        }
    }

    /// `isAttached` tells whether the image is there after all.
    func attach(imagePath: String, mountPoint: String, readOnly: Bool = false, owners: Bool = true, isAttached: () throws -> Bool) throws {
        let command = attachCommand(imagePath: imagePath, mountPoint: mountPoint, readOnly: readOnly, owners: owners)
        let mayHang = command[0] == "/usr/sbin/diskutil"
        if mayHang { try Self.requireOwnMountPoint(mountPoint) }
        try PowerWindow.check()
        let result = try runner.run(command[0], arguments: Array(command.dropFirst()), environment: [:],
                                    timeoutSeconds: mayHang ? 60 : 300)
        guard mayHang, result.exitCode == Self.timedOut else { return try Self.require(result, of: command) }
        // The time of a sleep or an eject can be over too, and then nothing more may start.
        try PowerWindow.check()
        cache.set(.hdiutil, until: now() + Self.retryAfter)
        guard try !isAttached() else { return }
        try attach(imagePath: imagePath, mountPoint: mountPoint, readOnly: readOnly, owners: owners, isAttached: isAttached)
    }

    /// macOS lets only the owner of a folder mount there. For anybody else diskutil opens a window
    /// that asks for an admin password, and the agent runs without anybody at the screen.
    private static func requireOwnMountPoint(_ path: String) throws {
        var folder = stat(), volume = statfs()
        guard lstat(path, &folder) == 0, statfs(path, &volume) == 0 else {
            throw CommandError("cannot inspect the folder \(path)", exitCode: 78)
        }
        guard volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0 else {
            throw CommandError("cannot mount on \(path): its disk ignores ownership, so macOS would ask for an admin password. "
                + "Use a folder on the internal disk.", exitCode: 78)
        }
        guard folder.st_uid == getuid() else {
            throw CommandError("cannot mount on \(path): the folder belongs to another user, so macOS would ask for an admin password.",
                               exitCode: 78)
        }
    }

    /// Always hdiutil: diskutil answers nobody while macOS shows a password window for any image.
    static func attachWithoutMountCommand(imagePath: String) -> [String] {
        ["/usr/bin/hdiutil", "attach", "-nomount", imagePath]
    }

    /// `target` is a mount point or a device node. Ejecting releases the whole image.
    public func ejectCommand(target: String, force: Bool) -> [String] {
        switch backend {
        case .diskutil:
            ["/usr/sbin/diskutil", "eject"] + (force ? ["force"] : []) + [target]
        case .hdiutil:
            ["/usr/bin/hdiutil", "detach"] + (force ? ["-force"] : []) + [target]
        }
    }

    public func infoCommand(imagePath: String) -> [String] {
        switch backend {
        case .diskutil:
            ["/usr/sbin/diskutil", "image", "info", imagePath]
        case .hdiutil:
            ["/usr/bin/hdiutil", "imageinfo", imagePath]
        }
    }

    // MARK: create

    /// The commands that create an empty APFS sparsebundle whose root folder belongs to the
    /// current user.
    ///
    /// `diskutil image create blank --fs APFS` gives a root folder owned by root, which the user
    /// cannot write to once ownership is enabled. So the image is created without a file system,
    /// attached without mounting, and formatted with `newfs_apfs -U uid -G gid`.
    public func createPlan(imagePath: String, size: String, volumeName: String) -> [String] {
        switch backend {
        case .diskutil:
            [
                ["/usr/sbin/diskutil", "image", "create", "blank", "--format", "UDSB", "--size", size, "--fs", "None", imagePath],
                ["/usr/sbin/diskutil", "image", "attach", "--noMount", imagePath],
                ["/sbin/newfs_apfs", "-U", "\(getuid())", "-G", "\(getgid())", "-v", volumeName, "<device>"],
                ["/usr/sbin/diskutil", "eject", "<device>"]
            ].map { $0.map(\.shellQuotedUnlessPlaceholder).joined(separator: " ") }
        case .hdiutil:
            [hdiutilCreateCommand(imagePath: imagePath, size: size, volumeName: volumeName).map(\.shellQuoted).joined(separator: " ")]
        }
    }

    public func create(imagePath: String, size: String, volumeName: String, fileManager: FileManager = .default) throws {
        switch backend {
        case .hdiutil:
            try createWithHdiutil(imagePath: imagePath, size: size, volumeName: volumeName, fileManager: fileManager)
        case .diskutil:
            try run(["/usr/sbin/diskutil", "image", "create", "blank", "--format", "UDSB", "--size", size, "--fs", "None", imagePath])
            guard let created = try StorageTransfer.info(imagePath), created.st_mode & S_IFMT == S_IFDIR else {
                throw CommandError("cannot identify newly created image at \(imagePath)", exitCode: 78)
            }
            let state = MountStateFactory.matching(runner)
            func stillOurs() throws -> Bool {
                guard let current = try StorageTransfer.info(imagePath) else { return false }
                return current.st_dev == created.st_dev && current.st_ino == created.st_ino
            }
            func ownsDevice(_ node: String) throws -> Bool {
                let attachments = try state.attachments().attachments(of: imagePath)
                return try stillOurs() && attachments.count == 1 && attachments[0].mountPoints.isEmpty
                    && attachments[0].devices.contains(node)
            }
            func release(_ node: String) throws {
                try ImageReleaseFactory.matching(runner, state: state, images: self)
                    .release(DiskImageAttachment(imagePath: imagePath, devices: [node], mountPoints: []), device: node, force: false)
            }
            var device: String?
            do {
                try run(["/usr/sbin/diskutil", "image", "attach", "--noMount", imagePath])
                guard let node = try state.attachments().attachments(of: imagePath).first?.wholeDisk, try ownsDevice(node) else {
                    throw CommandError("cannot verify the device of the new image. Inspect \(imagePath)", exitCode: 70)
                }
                device = node
                try run(["/sbin/newfs_apfs", "-U", "\(getuid())", "-G", "\(getgid())", "-v", volumeName, node])
                guard try ownsDevice(node) else { throw CommandError("attachment changed for \(imagePath)") }
                try release(node)
            } catch {
                // A disk number can be recycled. Never act on the earlier listing alone.
                guard let device, (try? ownsDevice(device)) == true,
                      (try? release(device)) != nil,
                      (try? state.attachments().attachments(of: imagePath).isEmpty) == true,
                      (try? stillOurs()) == true else {
                    throw CommandError("\(error). Cleanup unconfirmed. Inspect \(imagePath)",
                                       exitCode: (error as? CommandError)?.exitCode ?? 70)
                }
                try fileManager.removeItem(atPath: imagePath)
                throw error
            }
        }
    }

    /// macOS 15 can answer "Resource busy" for a moment. Only that is worth another try, and only
    /// after what the failed one left is gone.
    private func createWithHdiutil(imagePath: String, size: String, volumeName: String, fileManager: FileManager) throws {
        let command = hdiutilCreateCommand(imagePath: imagePath, size: size, volumeName: volumeName)
        guard try StorageTransfer.info(imagePath) == nil else {
            try run(command)
            return
        }
        for attempt in 1...5 {
            do {
                try run(command)
                return
            } catch let error as CommandError where error.message.contains("Resource busy") {
                if try StorageTransfer.info(imagePath) != nil {
                    guard (try? MountStateFactory.matching(runner).attachments().attachments(of: imagePath).isEmpty) == true else {
                        throw CommandError("\(error). Cleanup unconfirmed. Inspect \(imagePath)", exitCode: error.exitCode)
                    }
                    try fileManager.removeItem(atPath: imagePath)
                }
                guard attempt < 5 else { throw error }
                Thread.sleep(forTimeInterval: createPause)
            }
        }
    }

    private func hdiutilCreateCommand(imagePath: String, size: String, volumeName: String) -> [String] {
        ["/usr/bin/hdiutil", "create", "-size", size, "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", volumeName, imagePath]
    }

    @discardableResult
    private func run(_ command: [String]) throws -> ProcessResult {
        let result = try runner.run(command[0], arguments: Array(command.dropFirst()), environment: [:])
        try Self.require(result, of: command)
        return result
    }

    private static func require(_ result: ProcessResult, of command: [String]) throws {
        guard !result.succeeded else { return }
        let detail = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        throw CommandError(detail.isEmpty ? "command failed: \(command.joined(separator: " "))" : detail,
                           exitCode: result.exitCode == timedOut ? timedOut : 1)
    }
}

private final class BackendCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: (backend: DiskImageTool.Backend, until: TimeInterval)?

    /// `compute` also says for how many seconds its answer counts.
    func value(now: TimeInterval, _ compute: () -> (DiskImageTool.Backend, TimeInterval)) -> DiskImageTool.Backend {
        lock.withLock {
            if let cached, now < cached.until { return cached.backend }
            let (backend, seconds) = compute()
            cached = (backend, now + seconds)
            return backend
        }
    }

    func set(_ backend: DiskImageTool.Backend, until: TimeInterval) { lock.withLock { cached = (backend, until) } }
}

private extension String {
    var shellQuotedUnlessPlaceholder: String {
        self == "<device>" ? self : shellQuoted
    }
}
