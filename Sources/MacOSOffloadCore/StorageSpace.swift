import Darwin
import Foundation

/// What the images hold on the SSD, and the free space of this Mac.
public struct StorageSpace: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let bytes: Int64
    }

    public let components: [Item]
    public let totalBytes: Int64
    public let macFreeBytes: Int64
    /// Folders on the SSD without an image. Counting their files on every call would take too long.
    public let notCounted: [String]

    public var lines: [String] {
        var lines: [String] = []
        if !components.isEmpty {
            lines.append("On the SSD instead of this Mac: \(DiskUsage.text(totalBytes)) (space used in the images, not an exact saving)")
            lines += components.map { Setup.row("\($0.title) (\($0.id))", $0.bytes) }
        }
        if !notCounted.isEmpty { lines.append("Also on the SSD, not counted: \(notCounted.joined(separator: ", "))") }
        return lines + ["Free on this Mac: \(DiskUsage.text(macFreeBytes))"]
    }

    /// Measured, not calculated. `moved` is what was copied away from this Mac.
    public static func change(before: Int64?, after: Int64?, moved: Int64 = 0) -> String? {
        guard let after else { return nil }
        let now = "This Mac now has \(DiskUsage.text(after)) free"
        guard let before else { return now + "." }
        let gain = after - before
        var line = now + "."
        if abs(gain) >= 1_000_000 {
            line = now + ", \(DiskUsage.text(abs(gain))) \(gain > 0 ? "more" : "less") than before."
        }
        // Snapshots keep the blocks of files that are gone.
        if moved >= 100_000_000, gain < moved / 4 * 3 {
            line += " \(DiskUsage.text(moved)) moved. Local snapshots of macOS can hold the rest until macOS removes them, "
                + "usually within a day. To see them: tmutil listlocalsnapshots /"
        }
        return line
    }

    public static func macFree(home: String) -> Int64? { try? SpaceReserve.volumeFreeBytes(at: home) }
}

/// What the images and the backups use on the SSD itself. Counting their files takes time, so only
/// the detailed reports have it.
public struct SSDUsage: Codable, Equatable, Sendable {
    public struct Image: Codable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let path: String
        public let bytes: Int64
        /// Nil when the image is not mounted, because only a mounted one can tell.
        public let emptyBytes: Int64?
        /// False when there was no time to count everything.
        public let isComplete: Bool
    }

    public struct Backups: Codable, Equatable, Sendable {
        public let path: String
        public let bytes: Int64
        public let isComplete: Bool
    }

    public let images: [Image]
    public let backups: Backups?

    public var lines: [String] {
        var lines: [String] = []
        if !images.isEmpty { lines.append("Size of the images on the SSD:") }
        for image in images {
            let size = DiskUsage.Size(bytes: image.bytes, isComplete: image.isComplete).text
            let empty = image.emptyBytes.map { ", \(DiskUsage.text($0)) of it empty" } ?? ""
            lines.append("  \(image.title) (\(image.id)): \(size)\(empty)")
        }
        let empty = images.reduce(Int64(0)) { $0 + ($1.emptyBytes ?? 0) }
        if empty >= 1_000_000_000 {
            lines.append("  To give empty space back to the SSD: macos-offload mounts compact --detach")
        }
        if let backups {
            let size = DiskUsage.Size(bytes: backups.bytes, isComplete: backups.isComplete).text
            lines.append("Backups of your folders on the SSD: \(size) in \(backups.path). Delete them yourself when you no longer need them.")
        }
        return lines
    }
}

enum VolumeUse {
    /// Without the check of the mount point, an unmounted folder would show the numbers of this Mac.
    @Sendable static func used(_ mountPoint: String) -> Int64? {
        var info = statfs()
        guard let real = realpath(mountPoint, nil) else { return nil }
        defer { free(real) }
        guard statfs(real, &info) == 0 else { return nil }
        let mounted = withUnsafeBytes(of: &info.f_mntonname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard mounted == String(cString: real) else { return nil }
        // statfs of an image reports the free space of the disk below it, so ask for the used space itself.
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SPACEUSED)
        var answer = [UInt8](repeating: 0, count: 12)
        guard getattrlist(real, &wanted, &answer, answer.count, 0) == 0 else { return nil }
        // A 4 byte length, then the number.
        return answer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }
}

extension MountActions {
    /// Counts only components whose mount passed its checks.
    func space(config: StorageConfig, unavailable: [String]) -> StorageSpace? {
        guard let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
              let ids = try? Components.installedIDs(saved: saved), let free = StorageSpace.macFree(home: config.home) else { return nil }
        var items: [StorageSpace.Item] = []
        var folders: [String] = []
        for id in ids where !unavailable.contains(id) {
            guard let component = Components.component(id) else { continue }
            let mounts = component.mounts(config: config)
            if mounts.isEmpty { folders.append(id); continue }
            let used = mounts.compactMap { volumeUse($0.mountPoint) }
            if !used.isEmpty { items.append(StorageSpace.Item(id: id, title: component.title, bytes: used.reduce(0, +))) }
        }
        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
        return StorageSpace(components: items, totalBytes: total, macFreeBytes: free, notCounted: folders)
    }
}

extension MountActions {
    /// Reads files only. An image that is not mounted stays that way.
    func ssdUsage(config: StorageConfig, unavailable: [String], time: Duration = .seconds(10)) -> SSDUsage {
        let saved = (try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)).flatMap { $0 }
        let installed = saved.flatMap { try? Components.installedIDs(saved: $0) } ?? []
        var images: [SSDUsage.Image] = []
        let deadline = ContinuousClock.now + time
        // An image that is not in use needs its space too.
        for mount in ManagedMounts.catalogue(config: config) where (try? StorageTransfer.info(mount.imagePath)).flatMap({ $0 }) != nil {
            let size = DiskUsage.measure(mount.imagePath, until: deadline)
            guard size.bytes > 0 || !size.isComplete else { continue }
            let inUse = installed.contains(mount.id) && !unavailable.contains(mount.id) && !mount.readOnlyRuntime
            let used = inUse && size.isComplete ? volumeUse(mount.mountPoint) : nil
            images.append(SSDUsage.Image(id: mount.id, title: Components.component(mount.id)?.title ?? mount.id, path: mount.imagePath,
                                         bytes: size.bytes, emptyBytes: used.map { max(0, size.bytes - $0) }, isComplete: size.isComplete))
        }
        var backups: SSDUsage.Backups?
        if (try? StorageTransfer.entries(config.mountUserBackupRoot))?.isEmpty == false {
            let size = DiskUsage.measure(config.mountUserBackupRoot, until: ContinuousClock.now + time)
            backups = SSDUsage.Backups(path: config.mountUserBackupRoot, bytes: size.bytes, isComplete: size.isComplete)
        }
        return SSDUsage(images: images, backups: backups)
    }
}

/// Prints what is copied now, and a sign of life while a large copy runs.
public final class StepReporter: @unchecked Sendable {
    private let lock = NSLock()
    /// The shared queue has no thread left when other work blocks it.
    private let queue = DispatchQueue(label: "macos-offload.step-reporter")
    private let interval: TimeInterval
    private let write: @Sendable (String) -> Void
    private var timer: DispatchSourceTimer?

    public init(interval: TimeInterval = 60, _ write: @escaping @Sendable (String) -> Void) {
        self.interval = interval
        self.write = write
    }

    public func step(_ text: String) {
        lock.withLock {
            timer?.cancel()
            write(text)
            let started = Date()
            let next = DispatchSource.makeTimerSource(queue: queue)
            next.schedule(deadline: .now() + interval, repeating: interval)
            next.setEventHandler { [weak self, weak next] in
                guard let self, let next else { return }
                self.lock.withLock {
                    // The step can end while this handler waits for the lock.
                    guard !next.isCancelled else { return }
                    let minutes = Int(Date().timeIntervalSince(started) / 60)
                    self.write("Still busy: \(text), \(minutes) min so far")
                }
            }
            timer = next
            next.resume()
        }
    }

    /// Nothing is printed after this, until the next step.
    public func finish() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    deinit { timer?.cancel() }
}
