import Darwin
import Foundation

extension MountActions {
    public func compact(config given: StorageConfig, only: [String]?, dryRun: Bool) throws -> [String] {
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
            // Validate the batch first. Recheck each image in case another process attached it.
            let images = try mounts.map { try requireDetached($0, config: config) }
            return try zip(mounts, images).map { mount, original in
                if dryRun { return "would compact \(mount.imagePath)" }
                let current = try requireDetached(mount, config: config)
                guard original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
                    throw CommandError("image changed before compaction: \(mount.imagePath)", exitCode: 78)
                }
                // A large image can take hours. Stopping it halfway frees nothing.
                try runOrThrow(DiskImageTool.compactCommand(imagePath: mount.imagePath), timeoutSeconds: .infinity)
                return "compacted \(mount.imagePath)"
            }
        }
        if dryRun { return try work() }
        return try MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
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
            if PathMatching.same(attachment.imagePath, path) { return true }
            var other = stat()
            return stat(attachment.imagePath, &other) == 0
                && other.st_dev == image.st_dev && other.st_ino == image.st_ino
        }
        guard !attached, table.entry(at: mount.mountPoint) == nil,
              table.entry(at: path) == nil, table.nested(under: path).isEmpty else {
            throw CommandError("compact requires a detached image: \(path)", exitCode: 75)
        }
        guard let current = try StorageTransfer.info(path), current.st_dev == image.st_dev,
              current.st_ino == image.st_ino else {
            throw CommandError("image changed during attachment check: \(path)", exitCode: 78)
        }
        return current
    }
}
