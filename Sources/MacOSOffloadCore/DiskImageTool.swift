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

    public init(runner: CommandRunning) {
        self.runner = runner
    }

    public var backend: Backend {
        cache.value {
            // macOS 15 recognizes "image" but lacks --fs None. Check the option
            // before creating anything so the plan and all operations use one backend.
            guard let help = try? runner.run("/usr/sbin/diskutil", arguments: ["image", "create", "blank", "--help"],
                                             environment: [:], timeoutSeconds: 30),
                  help.succeeded else { return .hdiutil }
            let options = (help.stdout + "\n" + help.stderr).split { $0.isWhitespace || $0 == "[" || $0 == "]" }
            return options.contains("--fs") ? .diskutil : .hdiutil
        }
    }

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

    public func attachCommand(imagePath: String, mountPoint: String, readOnly: Bool = false) -> [String] {
        switch backend {
        case .diskutil:
            ["/usr/sbin/diskutil", "image", "attach", "--mountPoint", mountPoint, "--nobrowse", "--mountOptions", "owners"] + (readOnly ? ["--readOnly"] : []) + [imagePath]
        case .hdiutil:
            ["/usr/bin/hdiutil", "attach", imagePath, "-mountpoint", mountPoint, "-nobrowse", "-owners", "on"] + (readOnly ? ["-readonly"] : [])
        }
    }

    public func attachWithoutMountCommand(imagePath: String) -> [String] {
        backend == .diskutil ? ["/usr/sbin/diskutil", "image", "attach", "--noMount", imagePath]
            : ["/usr/bin/hdiutil", "attach", "-nomount", imagePath]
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
            try run(hdiutilCreateCommand(imagePath: imagePath, size: size, volumeName: volumeName))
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

    private func hdiutilCreateCommand(imagePath: String, size: String, volumeName: String) -> [String] {
        ["/usr/bin/hdiutil", "create", "-size", size, "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", volumeName, imagePath]
    }

    @discardableResult
    private func run(_ command: [String]) throws -> ProcessResult {
        let result = try runner.run(command[0], arguments: Array(command.dropFirst()), environment: [:])
        guard result.succeeded else {
            let detail = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw CommandError(detail.isEmpty ? "command failed: \(command.joined(separator: " "))" : detail)
        }
        return result
    }
}

private final class BackendCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: DiskImageTool.Backend?

    func value(_ compute: () -> DiskImageTool.Backend) -> DiskImageTool.Backend {
        lock.lock()
        defer { lock.unlock() }
        if let cached {
            return cached
        }
        let computed = compute()
        cached = computed
        return computed
    }
}

private extension String {
    var shellQuotedUnlessPlaceholder: String {
        self == "<device>" ? self : shellQuoted
    }
}
