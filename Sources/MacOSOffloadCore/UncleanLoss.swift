import Foundation

/// An image that was in use when its disk went away can be damaged. One that holds files that nobody
/// can make again is checked once before it is mounted again.
extension MountActions {
    /// Generous: 100,000 files take less than a second.
    static let checkLimit: TimeInterval = 60

    /// Called before a mount that is proven dead is taken away, so that a stop in between loses nothing.
    func markForCheck(_ mounts: [ManagedMount], config: StorageConfig) {
        let ids = mounts.map(\.id).filter { Components.component($0)?.data == .yours }
        guard !ids.isEmpty else { return }
        do {
            try saveUnchecked(config) { $0.formUnion(ids) }
        } catch {
            // Without the mark there is no check. Keeping the dead mount would be worse.
            logger.error("cannot remember to check \(ids.joined(separator: ", "), privacy: .public): \(describe(error), privacy: .public)")
        }
    }

    /// Nothing when the image needs no check. Throws when it is damaged: then it must not be mounted.
    func checkAfterLoss(_ mount: ManagedMount, config: StorageConfig, dryRun: Bool) throws -> [String] {
        let marked = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.unchecked ?? []
        guard marked.contains(mount.id) else { return [] }
        let plan = "check \(mount.imagePath.shellQuoted) for damage, because the SSD went away while it was in use"
        guard !dryRun else { return [plan] }

        try runOrThrow(images.attachWithoutMountCommand(imagePath: mount.imagePath))
        let attached = try state.attachments().attachments(of: mount.imagePath)
        guard attached.count == 1, attached[0].mountPoints.isEmpty, let disk = attached[0].wholeDisk else {
            throw CommandError("cannot tell which disk \(mount.imagePath) is", exitCode: 75)
        }
        let device = disk.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        let result = Result {
            try runner.run("/sbin/fsck_apfs", arguments: ["-n", device], environment: [:], timeoutSeconds: Self.checkLimit)
        }
        let release = Result { try eject(attached[0], force: false, dryRun: false) }
        try PowerWindow.check()

        // 8 is damage. 65 is a disk in use, 66 one that cannot be opened, and 124 and more a check that
        // took too long or was ended. Those say nothing about the files.
        let code = try result.get().exitCode
        let isUnknown = (64...78).contains(code) || code >= 124
        guard code == 0 || isUnknown else {
            throw CommandError(
                "\(mount.id) stays locked: the SSD went away while it was in use, and macOS now finds damage in it. "
                    + "Open \(mount.imagePath) in Disk Utility, run First Aid and eject it. Then run macos-offload mounts repair.",
                exitCode: 78
            )
        }
        _ = try release.get()
        guard code == 0 else {
            logger.error("the check of \(mount.id, privacy: .public) ended with \(code)")
            return [plan, "Warning: \(mount.id) was not checked for damage, because the check did not finish. The next connection tries again."]
        }
        try saveUnchecked(config) { $0.remove(mount.id) }
        return [plan]
    }

    private func saveUnchecked(_ config: StorageConfig, _ change: (inout Set<String>) -> Void) throws {
        guard var snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager) else { return }
        var ids = Set(snapshot.unchecked ?? [])
        change(&ids)
        let unchecked = ids.isEmpty ? nil : ids.sorted()
        guard unchecked != snapshot.unchecked else { return }
        snapshot.unchecked = unchecked
        try MountLifecycleFiles.write(snapshot: snapshot, config: config, fileManager: fileManager)
    }
}
