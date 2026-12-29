import Foundation

/// An image that was in use when its disk went away can be damaged. One that holds files that nobody
/// can make again is checked once before it is mounted again.
extension MountActions {
    /// Generous: 100,000 files take less than a second.
    static let checkLimit: TimeInterval = 60

    private static func isYours(_ mount: ManagedMount) -> Bool { Components.component(mount.id)?.data == .yours }

    func markInUse(_ mount: ManagedMount, config: StorageConfig) {
        guard Self.isYours(mount), !InUseMark.isSet(on: mount.imagePath) else { return }
        do { try InUseMark.set(on: mount.imagePath) }
        catch {
            logger.error("\(describe(error), privacy: .public)")
            // Then the home folder remembers it, and the next mount checks the image whatever happens.
            markForCheck([mount], config: config)
        }
    }

    /// After an attach that macOS refused. A check that was owed before it stays.
    func takeBackMark(_ mount: ManagedMount, wasOwed: Bool, config: StorageConfig) {
        InUseMark.clear(on: mount.imagePath)
        guard !wasOwed else { return }
        do { try change(config) { $0.unchecked = Self.without(mount.id, $0.unchecked) } }
        catch { logger.error("\(describe(error), privacy: .public)") }
    }

    func isCheckOwed(_ mount: ManagedMount, config: StorageConfig) -> Bool {
        MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.unchecked?.contains(mount.id) == true
    }

    /// Called before a mount that is proven dead is taken away, so that a stop in between loses nothing.
    func markForCheck(_ mounts: [ManagedMount], config: StorageConfig) {
        let ids = mounts.filter(Self.isYours).map(\.id)
        guard !ids.isEmpty else { return }
        do {
            try change(config, orNew: true) { $0.unchecked = Set($0.unchecked ?? []).union(ids).sorted() }
        } catch {
            // Without the mark there is no check. Keeping the dead mount would be worse.
            logger.error("cannot remember to check \(ids.joined(separator: ", "), privacy: .public): \(describe(error), privacy: .public)")
        }
    }

    enum CheckAfterLoss { case notNeeded, good, unanswered }

    /// The caller knows that the image is not mounted. Nothing when it needs no check. Throws when it is
    /// damaged: then it must not be mounted.
    func checkAfterLoss(_ mount: ManagedMount, config: StorageConfig, dryRun: Bool) throws -> [String] {
        let plan = "check \(mount.imagePath.shellQuoted) for damage, because the SSD went away while it was in use"
        guard !dryRun else { return needsCheck(mount, config: config) ? [plan] : [] }
        switch try checkAfterLoss(mount, config: config) {
        case .notNeeded: return []
        case .good: return [plan]
        case .unanswered:
            return [plan, "Warning: \(mount.id) was not checked for damage, because the check did not finish. The next connection tries again."]
        }
    }

    private func needsCheck(_ mount: ManagedMount, config: StorageConfig) -> Bool {
        InUseMark.isLeft(on: mount.imagePath) || isCheckOwed(mount, config: config)
    }

    func checkAfterLoss(_ mount: ManagedMount, config: StorageConfig) throws -> CheckAfterLoss {
        guard needsCheck(mount, config: config) else { return .notNeeded }
        // Without an answer the image is mounted and closed again, which takes its own mark away.
        markForCheck([mount], config: config)

        let result = Result { try answerOfCheck(mount) }
        // Whatever stopped the check, the image was attached only for it.
        let release = Result { try releaseAfterCheck(mount) }
        try PowerWindow.check()

        // 8 is damage. 65 is a disk in use, 66 one that cannot be opened, and 124 and more a check that
        // took too long or was ended. Those say nothing about the files.
        let code = try result.get()
        let isUnknown = (64...78).contains(code) || code >= 124
        guard code == 0 || isUnknown else {
            try change(config) { $0.damaged = Set($0.damaged ?? []).union([mount.id]).sorted() }
            throw Self.damage(mount)
        }
        try release.get()
        guard code == 0 else {
            logger.error("the check of \(mount.id, privacy: .public) ended with \(code)")
            return .unanswered
        }
        InUseMark.clear(on: mount.imagePath)
        try change(config) {
            $0.unchecked = Self.without(mount.id, $0.unchecked)
            $0.damaged = Self.without(mount.id, $0.damaged)
        }
        return .good
    }

    private func answerOfCheck(_ mount: ManagedMount) throws -> Int32 {
        try runOrThrow(DiskImageTool.attachWithoutMountCommand(imagePath: mount.imagePath))
        let attached = try state.attachments().attachments(of: mount.imagePath)
        guard attached.count == 1, attached[0].mountPoints.isEmpty, let disk = attached[0].wholeDisk else {
            throw CommandError("cannot tell which disk \(mount.imagePath) is", exitCode: 75)
        }
        let device = disk.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        return try runner.run("/sbin/fsck_apfs", arguments: ["-n", device], environment: [:], timeoutSeconds: Self.checkLimit).exitCode
    }

    /// A sleep or an eject of the SSD ends the window of the check, and then nothing else could take
    /// the image away. So this has a short one of its own.
    private func releaseAfterCheck(_ mount: ManagedMount) throws {
        let window = PowerWindow.current.map { _ in PowerWindow(deadline: .now + .seconds(5)) { true } }
        try PowerWindow.$current.withValue(window) {
            for attachment in try state.attachments().attachments(of: mount.imagePath) where attachment.mountPoints.isEmpty {
                _ = try eject(attachment, force: false, dryRun: false)
            }
        }
    }

    /// The check attaches and ejects the image, and each of that is an event that wakes the agent.
    /// Without this it would check again for ever, and eject the image that the user repairs.
    func requireNoKnownDamage(_ mount: ManagedMount, config: StorageConfig) throws {
        let damaged = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.damaged ?? []
        guard !damaged.contains(mount.id) else { throw Self.damage(mount) }
    }

    /// The user asked, so every image is checked again.
    func forgetDamage(_ config: StorageConfig) throws {
        try change(config) { $0.damaged = nil }
    }

    private static func damage(_ mount: ManagedMount) -> CommandError {
        CommandError(
            "\(mount.id) stays locked: the SSD went away while it was in use, and macOS now finds damage in it. "
                + "Open \(mount.imagePath) in Disk Utility, run First Aid and eject it. Then run macos-offload mounts repair.",
            exitCode: 78
        )
    }

    private static func without(_ id: String, _ ids: [String]?) -> [String]? {
        let left = (ids ?? []).filter { $0 != id }
        return left.isEmpty ? nil : left
    }

    /// `orNew`: also without a snapshot, because this may be the only place that remembers it.
    private func change(_ config: StorageConfig, orNew: Bool = false, _ change: (inout MountLifecycleSnapshot) -> Void) throws {
        let previous = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)
        guard var snapshot = try previous ?? (orNew ? newSnapshot(config) : nil) else { return }
        change(&snapshot)
        guard snapshot != previous else { return }
        try MountLifecycleFiles.write(snapshot: snapshot, config: config, fileManager: fileManager)
    }

    private func newSnapshot(_ config: StorageConfig) throws -> MountLifecycleSnapshot {
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
        return MountLifecycleSnapshot(state: .reconciling, rootPath: config.root, volumeUUID: saved?.volumeUUID, mountedIDs: [])
    }
}
