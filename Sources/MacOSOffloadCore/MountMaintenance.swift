import Darwin
import Foundation

extension MountActions {
    /// With `detach`, an image that is mounted and not in use is detached for this and mounted again.
    public func compact(config given: StorageConfig, only: [String]?, dryRun: Bool, detach: Bool = false) throws -> [String] {
        func work() throws -> [String] {
            try MountOperation.requireClear(given)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
                throw CommandError("no managed images installed", exitCode: 78)
            }
            let ids = try Components.installedIDs(saved: saved)
            let config = try resolvedConfig(given)
            let mounts = Components.mounts(ids: ids, config: config).filter {
                !$0.readOnlyRuntime && (only?.contains($0.id) ?? true)
            }
            guard !mounts.isEmpty, Set(only ?? []).isSubset(of: mounts.map(\.id)) else {
                throw CommandError("select installed writable image components with --only", exitCode: 64)
            }
            if detach { return try compactMounted(mounts, config: config, dryRun: dryRun) }
            // Validate the batch first. Recheck each image in case another process attached it.
            let images = try mounts.map { try requireDetached($0, config: config) }
            return try zip(mounts, images).map { mount, original in
                if dryRun { return "would compact \(mount.imagePath)" }
                return try compactDetached(mount, original, before: DiskUsage.bytes(mount.imagePath), config: config)
            }
        }
        if dryRun { return try work() }
        return try MountLifecycleFiles.withLock(config: given, fileManager: fileManager) { try pausingLegacyAgents(given, work) }
    }

    private func compactDetached(_ mount: ManagedMount, _ original: stat, before: Int64, config: StorageConfig) throws -> String {
        let current = try requireDetached(mount, config: config)
        guard original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
            throw CommandError("image changed before compaction: \(mount.imagePath)", exitCode: 78)
        }
        // A large image can take hours. Stopping it halfway frees nothing.
        try runOrThrow(DiskImageTool.compactCommand(imagePath: mount.imagePath), timeoutSeconds: .infinity)
        return "compacted \(mount.imagePath), freed \(DiskUsage.text(before - DiskUsage.bytes(mount.imagePath)))"
    }

    private func compactMounted(_ mounts: [ManagedMount], config: StorageConfig, dryRun: Bool) throws -> [String] {
        let table = try state.mounts()
        let mounted = mounts.filter { table.entry(at: $0.mountPoint) != nil }
        _ = try verifiedMountedIDs(mounts: mounted)
        for mount in mounts where !mounted.contains(mount) { _ = try requireDetached(mount, config: config) }
        if dryRun {
            return mounts.map { mount in
                mounted.contains(mount) ? "would detach \(mount.mountPoint), compact \(mount.imagePath) and mount it again"
                    : "would compact \(mount.imagePath), which is not mounted"
            }
        }
        try requireIdle(mounted, table: table, config: config)

        // Before the detach, because that can already give space back.
        let sizes = mounts.map { DiskUsage.bytes($0.imagePath) }
        var detached: [ManagedMount] = []
        var results: [String] = []
        var failure: Error?
        do {
            for mount in mounted.detachOrder {
                detached.append(mount)
                _ = try unmount(managedMount: mount, dryRun: false, unlock: false)
            }
            let images = try mounts.map { try requireDetached($0, config: config) }
            for (index, mount) in mounts.enumerated() {
                results.append(try compactDetached(mount, images[index], before: sizes[index], config: config))
            }
        } catch { failure = error }
        // Whatever happened, nothing may stay detached.
        var problems: [String] = []
        for mount in mounts where detached.contains(mount) {
            do { _ = try self.mount(managedMount: mount, dryRun: false, rollback: nil) }
            catch { problems.append("\(mount.id) is not mounted: \(describe(error))") }
        }
        guard failure == nil, problems.isEmpty else {
            var lines = failure.map { [describe($0)] } ?? []
            lines += problems
            if !problems.isEmpty { lines.append("Run macos-offload mounts repair to mount it again.") }
            lines += results
            throw CommandError(lines.joined(separator: "\n"), exitCode: (failure as? CommandError)?.exitCode ?? 75)
        }
        return results
    }

    private func requireIdle(_ mounts: [ManagedMount], table: [MountEntry], config: StorageConfig) throws {
        let installed = try ManagedMounts.installed(config: config, fileManager: fileManager)
        let prep = EjectPreparation(runner: runner, profiles: installed.profileArguments(config))
        // Simulators need their runtimes, and Xcode, as much as their own folder.
        let needsSimulatorsOff = mounts.contains { $0.isDeviceSet || $0.isRuntime || $0.id == "xcode-apps" }
        for set in installed where needsSimulatorsOff && set.isDeviceSet { try prep.requireShutdown(at: set.mountPoint) }
        let nested = mounts.flatMap { table.nested(under: $0.mountPoint) }.map(\.mountPoint)
        guard nested.isEmpty else {
            throw CommandError("eject these volumes first: " + nested.joined(separator: ", "), exitCode: 75)
        }
        let inUse = prep.advice(prep.holders(on: mounts.compactMap { table.entry(at: $0.mountPoint)?.mountPoint }, ignoring: []))
        guard inUse.isEmpty else {
            throw CommandError("The images are in use. Nothing was detached. To continue:\n" + inUse, exitCode: 75)
        }
    }

    private func requireDetached(_ mount: ManagedMount, config: StorageConfig) throws -> stat {
        let path = mount.imagePath
        try StorageTransfer.checkPath(path, below: config.root)
        guard let root = try StorageTransfer.info(config.root), root.st_mode & S_IFMT == S_IFDIR,
              let image = try StorageTransfer.info(path), root.st_dev == image.st_dev else {
            throw CommandError("expected an image on the configured volume: \(path)", exitCode: 78)
        }
        try StorageTransfer.checkAPFS(path)
        let table = try state.mounts()
        let attached = try state.attachments().contains { attachment in
            if ![attachment].attachments(of: mount, probe: probe).isEmpty { return true }
            var other = stat()
            return stat(attachment.imagePath, &other) == 0
                && other.st_dev == image.st_dev && other.st_ino == image.st_ino
        }
        guard !attached, table.entry(at: mount.mountPoint) == nil,
              table.entry(at: path) == nil, table.nested(under: path).isEmpty else {
            let ours = table.entry(at: mount.mountPoint) != nil
            throw CommandError("compact requires a detached image: \(path)" + (ours
                ? "\nTo detach it for this and mount it again: macos-offload mounts compact --detach" : ""), exitCode: 75)
        }
        guard let current = try StorageTransfer.info(path), current.st_dev == image.st_dev,
              current.st_ino == image.st_ino else {
            throw CommandError("image changed during attachment check: \(path)", exitCode: 78)
        }
        return current
    }
}
