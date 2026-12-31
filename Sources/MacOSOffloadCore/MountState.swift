import Darwin
import Foundation
import IOKit

/// One line of the mount table.
public struct MountEntry: Equatable, Sendable {
    public let device: String
    public let mountPoint: String
    public let fileSystem: String
    /// True when the volume is mounted with ownership ignored ("noowners").
    public let ownersIgnored: Bool

    public init(device: String, mountPoint: String, fileSystem: String, ownersIgnored: Bool) {
        self.device = device
        self.mountPoint = mountPoint
        self.fileSystem = fileSystem
        self.ownersIgnored = ownersIgnored
    }

    public var summary: String {
        "\(device) on \(mountPoint) (\(fileSystem)\(ownersIgnored ? ", noowners" : ""))"
    }
}

/// One attached disk image: where its file lives, which devices it provides, where they are mounted.
public struct DiskImageAttachment: Equatable, Sendable {
    public let imagePath: String
    public let devices: [String]
    public let mountPoints: [String]

    public init(imagePath: String, devices: [String], mountPoints: [String]) {
        self.imagePath = imagePath
        self.devices = devices
        self.mountPoints = mountPoints
    }

    /// The device to eject to release the whole image, for example /dev/disk12.
    public var wholeDisk: String? {
        devices.first(where: Self.isWholeDisk)
    }

    static func isWholeDisk(_ device: String) -> Bool {
        let number = device.dropFirst("/dev/disk".count)
        return device.hasPrefix("/dev/disk") && !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

/// Reads what is mounted and which disk images are attached. Both calls throw when the
/// answer cannot be obtained: "cannot tell" must never be read as "not mounted".
public protocol MountStateReading: Sendable {
    func mounts() throws -> [MountEntry]
    func attachments() throws -> [DiskImageAttachment]
}

public enum MountStateError {
    public static func mountTable(_ detail: String) -> CommandError {
        CommandError("cannot read the mount table\(detail.isEmpty ? "" : ": \(detail)")", exitCode: 69)
    }

    public static func attachments(_ detail: String) -> CommandError {
        CommandError("cannot list attached disk images\(detail.isEmpty ? "" : ": \(detail)")", exitCode: 69)
    }
}

public extension Array where Element == MountEntry {
    func entry(at mountPoint: String) -> MountEntry? {
        first { PathMatching.same($0.mountPoint, mountPoint) }
    }

    func nested(under mountPoint: String) -> [MountEntry] {
        filter { PathMatching.isDescendant($0.mountPoint, of: mountPoint) }
    }
}

public extension Array where Element == DiskImageAttachment {
    func attachments(of imagePath: String) -> [DiskImageAttachment] {
        filter { PathMatching.same($0.imagePath, imagePath) }
    }

    func contains(imagePath: String, mountedAt mountPoint: String) -> Bool {
        attachments(of: imagePath).contains { attachment in
            attachment.mountPoints.contains { PathMatching.same($0, mountPoint) }
        }
    }

    /// The attachments of our image. One that macOS lists at an earlier place of the disk counts too,
    /// if its mount answers: what an unplug left behind looks the same, but is dead.
    internal func attachments(of mount: ManagedMount, probe: MountProbing) -> [DiskImageAttachment] {
        filter { attachment in
            if PathMatching.same(attachment.imagePath, mount.imagePath) { return true }
            let earlier = mount.earlierImagePaths ?? []
            return earlier.contains { PathMatching.same(attachment.imagePath, $0) }
                && !attachment.mountPoints.contains { probe.isDead(mountPoint: $0) }
        }
    }

    /// Our image is mounted where it belongs.
    internal func show(_ mount: ManagedMount, probe: MountProbing) -> Bool {
        let here = filter { $0.mountPoints.contains { PathMatching.same($0, mount.mountPoint) } }
        return !here.attachments(of: mount, probe: probe).isEmpty
    }

    func attachments(under directory: String) -> [DiskImageAttachment] {
        filter { PathMatching.isDescendant($0.imagePath, of: directory) }
    }
}

/// Path comparison that tolerates /tmp vs /private/tmp.
public enum PathMatching {
    public static func same(_ lhs: String, _ rhs: String) -> Bool {
        !candidates(lhs).isDisjoint(with: candidates(rhs))
    }

    public static func isDescendant(_ path: String, of parent: String) -> Bool {
        let parents = candidates(parent).map { $0.hasSuffix("/") ? $0 : "\($0)/" }
        return candidates(path).contains { candidate in
            parents.contains { candidate.hasPrefix($0) }
        }
    }

    /// Purely textual: no file system call, so a dead mount point can never make this hang.
    /// Covers "." and "..", trailing slashes, and the /private spelling of /tmp, /var and /etc.
    static func candidates(_ path: String) -> Set<String> {
        var candidates: Set<String> = [path, normalized(path)]
        for candidate in candidates {
            for prefix in ["/tmp", "/var", "/etc"] {
                if candidate == prefix || candidate.hasPrefix("\(prefix)/") {
                    candidates.insert("/private\(candidate)")
                } else if candidate == "/private\(prefix)" || candidate.hasPrefix("/private\(prefix)/") {
                    candidates.insert(String(candidate.dropFirst("/private".count)))
                }
            }
        }
        return candidates
    }

    static func normalized(_ path: String) -> String {
        guard path.hasPrefix("/") else {
            return path
        }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".":
                continue
            case "..":
                _ = parts.popLast()
            default:
                parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}

/// Reads the state through `mount` and `hdiutil info`. Used with injected runners (tests) and
/// kept as the path for anything that only has a `CommandRunning`.
public struct CommandMountState: MountStateReading {
    private let runner: CommandRunning

    public init(runner: CommandRunning) {
        self.runner = runner
    }

    public func mounts() throws -> [MountEntry] {
        let result: ProcessResult
        do {
            result = try runner.run("/sbin/mount", arguments: [], environment: [:], timeoutSeconds: 30)
        } catch {
            throw MountStateError.mountTable((error as? CommandError)?.message ?? error.localizedDescription)
        }
        guard result.succeeded else {
            throw MountStateError.mountTable(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return TextParsers.mountEntries(in: result.stdout)
    }

    public func attachments() throws -> [DiskImageAttachment] {
        let result: ProcessResult
        do {
            result = try runner.run("/usr/bin/hdiutil", arguments: ["info"], environment: [:], timeoutSeconds: 30)
        } catch {
            throw MountStateError.attachments((error as? CommandError)?.message ?? error.localizedDescription)
        }
        guard result.succeeded else {
            throw MountStateError.attachments(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return TextParsers.hdiutilAttachments(in: result.stdout)
    }
}

/// Reads the state straight from the kernel: the mount table with getfsstat and attached
/// disk images from the I/O Registry. No subprocess, so nothing to time out or to deprecate.
public struct SystemMountState: MountStateReading {
    public init() {}

    public func mounts() throws -> [MountEntry] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count >= 0 else {
            throw MountStateError.mountTable(String(cString: strerror(errno)))
        }
        // Room for mounts that appear between the two calls.
        var buffer = Array<statfs>(repeating: .init(), count: Int(count) + 8)
        let size = Int32(MemoryLayout<statfs>.stride * buffer.count)
        let filled = getfsstat(&buffer, size, MNT_NOWAIT)
        guard filled >= 0 else {
            throw MountStateError.mountTable(String(cString: strerror(errno)))
        }
        return buffer.prefix(Int(filled)).map { entry in
            var entry = entry
            return MountEntry(
                device: Self.string(&entry.f_mntfromname),
                mountPoint: Self.string(&entry.f_mntonname),
                fileSystem: Self.string(&entry.f_fstypename),
                ownersIgnored: entry.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
            )
        }
    }

    public func attachments() throws -> [DiskImageAttachment] {
        let mounted = try mounts()
        var result: [DiskImageAttachment] = []
        // DiskImages2 (current) publishes the image as a URL; the older driver as path bytes.
        for (className, key) in [("AppleDiskImageDevice", "DiskImageURL"), ("IOHDIXHDDriveOutKernel", "image-path")] {
            var iterator: io_iterator_t = 0
            let status = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator)
            guard status == KERN_SUCCESS else {
                throw MountStateError.attachments("I/O Registry lookup failed (\(status))")
            }
            defer { IOObjectRelease(iterator) }

            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                guard let imagePath = Self.imagePath(of: service, key: key) else {
                    continue
                }
                let devices = Self.bsdDevices(below: service)
                let mountPoints = mounted.filter { devices.contains($0.device) }.map(\.mountPoint)
                result.append(DiskImageAttachment(imagePath: imagePath, devices: devices, mountPoints: mountPoints))
            }
        }
        return result
    }

    private static func imagePath(of service: io_registry_entry_t, key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else {
            return nil
        }
        if let text = value as? String {
            if text.hasPrefix("/") {
                return URL(fileURLWithPath: text).standardizedFileURL.path
            }
            guard let url = URL(string: text), url.isFileURL else {
                return nil
            }
            return url.standardizedFileURL.path
        }
        if let data = value as? Data {
            let bytes = data.prefix { $0 != 0 }
            guard let text = String(data: Data(bytes), encoding: .utf8), text.hasPrefix("/") else {
                return nil
            }
            return URL(fileURLWithPath: text).standardizedFileURL.path
        }
        return nil
    }

    private static func bsdDevices(below service: io_registry_entry_t) -> [String] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            service,
            kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var devices: [String] = []
        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            if let name = IORegistryEntryCreateCFProperty(child, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String {
                let device = "/dev/\(name)"
                if !devices.contains(device) {
                    devices.append(device)
                }
            }
        }
        return devices
    }

    private static func string<T>(_ tuple: inout T) -> String {
        withUnsafePointer(to: &tuple) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
        }
    }
}

public enum MountStateFactory {
    /// The state reader that matches a runner: the kernel for the real runner, text for injected ones.
    public static func matching(_ runner: CommandRunning) -> MountStateReading {
        runner is SystemCommandRunner ? SystemMountState() : CommandMountState(runner: runner)
    }
}

/// Tells a dead mount from a live one.
///
/// A missing image file is not proof: the volume may have been renamed while its images stay
/// mounted and alive. Reads are no proof either: they are answered from memory. Seen on a
/// disposable image: setting the root folder's timestamps and forcing a full sync succeeds on a live
/// mount and fails on a mount whose disk was pulled.
public protocol MountProbing: Sendable {
    func isDead(mountPoint: String) -> Bool
    func ask(mountPoint: String) -> MountAnswer
}

/// `text` is what macOS said, for the log and the message about a folder that stays.
public struct MountAnswer: Sendable {
    public let isDead: Bool
    public let text: String
}

extension MountProbing {
    public func ask(mountPoint: String) -> MountAnswer {
        let isDead = isDead(mountPoint: mountPoint)
        return MountAnswer(isDead: isDead, text: isDead ? "dead" : "alive")
    }
}

public struct SystemMountProbe: MountProbing {
    public init() {}

    public func isDead(mountPoint: String) -> Bool { ask(mountPoint: mountPoint).isDead }

    public func ask(mountPoint: String) -> MountAnswer {
        func text(_ code: Int32) -> String { code == 0 ? "ok" : String(cString: strerror(code)) }
        let descriptor = open(mountPoint, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            let code = errno
            return MountAnswer(isDead: Self.meansDead(code), text: "open \(text(code))")
        }
        defer { close(descriptor) }
        // A clean full sync can succeed from cache even on a dead attachment.
        // Set the existing timestamps via the same descriptor to force metadata
        // through the device without moving the directory's modification time.
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            let code = errno
            return MountAnswer(isDead: Self.answerMeansDead(code), text: "stat \(text(code))")
        }
        let times = futimens(descriptor, [metadata.st_atimespec, metadata.st_mtimespec]) == 0 ? 0 : errno
        if Self.answerMeansDead(times) { return MountAnswer(isDead: true, text: "times \(text(times))") }
        let sync = fcntl(descriptor, F_FULLFSYNC) == -1 ? errno : 0
        return MountAnswer(isDead: Self.answerMeansDead(sync), text: "times \(text(times)), sync \(text(sync))")
    }

    /// The folder is open, so an error about a wrong descriptor or a missing file or folder is not
    /// about it. The driver hands on what it got for the image file below. All but ENOENT were seen after
    /// an unplug. An image whose folder or disk is only renamed stays open there and answers well.
    static func answerMeansDead(_ code: Int32) -> Bool {
        [EBADF, ENOENT, ENOTDIR].contains(code) || meansDead(code)
    }

    /// Only errors that say "the device is gone". Anything else is unknown, and unknown is alive.
    static func meansDead(_ code: Int32) -> Bool {
        code == ENXIO || code == EIO || code == ENODEV
    }
}

/// For injected runners: the given mount points are dead, everything else is alive.
public struct StaticMountProbe: MountProbing {
    private let dead: Set<String>

    public init(dead: Set<String> = []) {
        self.dead = dead
    }

    public func isDead(mountPoint: String) -> Bool {
        dead.contains { PathMatching.same($0, mountPoint) }
    }
}

public enum MountProbeFactory {
    public static func matching(_ runner: CommandRunning) -> MountProbing {
        runner is SystemCommandRunner ? SystemMountProbe() : StaticMountProbe()
    }
}
