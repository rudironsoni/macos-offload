import Darwin
import Foundation

extension MountActions {
    /// An image keeps what its files used once. It gives that back while it is as small as it can be.
    /// With `detach`, an image that is mounted and not in use is detached for this and mounted again.
    public func compact(config given: StorageConfig, only: [String]?, dryRun: Bool, detach: Bool = false) throws -> [String] {
        func work() throws -> [String] {
            try MountOperation.requireClear(given)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
                throw try notInstalled(given)
            }
            let ids = try Components.installedIDs(saved: saved)
            let config = try resolvedConfig(given)
            let mounts = Components.mounts(ids: ids, config: config).filter {
                !$0.readOnlyRuntime && (only?.contains($0.id) ?? true)
            }
            guard !mounts.isEmpty, Set(only ?? []).isSubset(of: mounts.map(\.id)) else {
                throw CommandError("select installed writable image components with --only", exitCode: 64)
            }
            if !detach {
                // Validate the batch first. Each image is checked again in case another process attached it.
                for mount in mounts { _ = try requireDetached(mount, config: config) }
                if dryRun { return mounts.map { "would compact \($0.imagePath)" } }
            }
            return try compact(mounts, config: config, saved: saved, dryRun: dryRun)
        }
        if dryRun { return try work() }
        return try MountLifecycleFiles.withLock(config: given, fileManager: fileManager) {
            // Ctrl-C waits until every image has its size back and is mounted again.
            let interrupts = InterruptHold()
            interrupts.begin()
            defer { interrupts.release() }
            return try pausingLegacyAgents(given, work)
        }
    }

    private func compact(_ mounts: [ManagedMount], config: StorageConfig, saved: MountConfiguration, dryRun: Bool) throws -> [String] {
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
        for mount in mounts where !mounted.contains(mount) { try requireChecked(mount, config: config) }

        // Before the detach, because that can already give space back.
        let sizes = mounts.map { DiskUsage.bytes($0.imagePath) }
        var results: [String] = []
        var journal: MountOperation?
        do {
            if let failure = unmount(mounted, dryRun: false, unlock: false).first { throw failure }
            for mount in mounted { try requireChecked(mount, config: config) }
            let originals = try mounts.map { try requireDetached($0, config: config) }
            // From the first change on, an image can be too small to use. Whoever goes on after a
            // stop finds the old sizes here.
            var record = try MountOperation(kind: .compact, config: config, uuid: saved.volumeUUID, previous: saved,
                                            mounts: mounts, table: table)
            record.images = Dictionary(uniqueKeysWithValues: zip(mounts, originals).map { ($0.id, UInt64($1.st_ino)) })
            record.sizes = Dictionary(uniqueKeysWithValues: try mounts.map { ($0.id, try images.size(imagePath: $0.imagePath)) })
            try record.save(config)
            journal = record
            for (index, mount) in mounts.enumerated() {
                guard !isStopped() else { throw Self.stopped }
                let current = try requireDetached(mount, config: config)
                guard let size = record.sizes?[mount.id], originals[index].st_dev == current.st_dev,
                      originals[index].st_ino == current.st_ino else {
                    throw CommandError("image changed before compaction: \(mount.imagePath)", exitCode: 78)
                }
                // A large image can take hours. Stopping it halfway frees nothing.
                try savingOthers(config) {
                    try runOrThrow(DiskImageTool.shrinkCommand(imagePath: mount.imagePath, from: size), timeoutSeconds: .infinity)
                    try requireSame(mount, as: UInt64(current.st_ino))
                    try compactUntilStopped(mount)
                    try requireSame(mount, as: UInt64(current.st_ino))
                    try putSizeBack(mount, size)
                }
                try record.record(mount.id, config: config)
                journal = record
                let freed = max(0, sizes[index] - DiskUsage.bytes(mount.imagePath))
                results.append("compacted \(mount.imagePath), freed \(DiskUsage.text(freed))")
            }
        } catch {
            // Whatever happened, no image may stay small or detached.
            let end = finishCompact(journal, mounted: mounted, config: config)
            let text = ([describe(error)] + end.problems + end.notes + results).joined(separator: "\n")
            // The signal that waits ends this process before anybody can print the error.
            if isStopped() { onStep?(text) }
            throw CommandError(text, exitCode: (error as? CommandError)?.exitCode ?? 75)
        }
        let end = finishCompact(journal, mounted: mounted, config: config)
        guard end.problems.isEmpty else { throw CommandError((end.problems + results).joined(separator: "\n"), exitCode: 75) }
        return results
    }

    /// Resizing moves data. That can make damage worse, so here a check without an answer is not enough.
    private func requireChecked(_ mount: ManagedMount, config: StorageConfig) throws {
        guard try checkAfterLoss(mount, config: config) == .unanswered else { return }
        throw CommandError("\(mount.id) was not checked for damage after the SSD went away, because the check did not finish. "
            + "Nothing was compacted. Run the command again to check it again.", exitCode: 75)
    }

    private static let stopped = CommandError("Stopped before everything was compacted.", exitCode: 130)

    /// hdiutil cleans up when somebody asks it to stop. When its parent dies instead, its helper stays
    /// and keeps the image. So a stop goes to hdiutil first, and we wait for its end.
    private func compactUntilStopped(_ mount: ManagedMount) throws {
        do {
            try PowerWindow.$current.withValue(PowerWindow(deadline: nil, valid: { [isStopped] in !isStopped() })) {
                try runOrThrow(DiskImageTool.compactCommand(imagePath: mount.imagePath), timeoutSeconds: .infinity)
            }
        } catch where isStopped() { throw Self.stopped }
    }

    /// What macOS starts to work on an image. Nobody else can resize the image meanwhile.
    private static let imageTools = ["diskimages-helper", "hdiutil", "diskutil", "diskimagescontroller"]

    /// The caller proved that the image is not attached. Waits a moment for one of our tools. After a
    /// `refusal` of macOS, everybody who has the image open can be the reason.
    private func requireNobodyHasOpen(_ mount: ManagedMount, config: StorageConfig, after refusal: Error? = nil) throws {
        let image = mount.imagePath
        let files = [image] + ["token", "lock", "bands", "Info.plist"].map { image + "/" + $0 }
        let prep = preparation(config, mounts: [])
        let deadline = ContinuousClock.now + .seconds(ejectPatience)
        while let use = prep.diskUse(on: files) {
            let holder = use.running.first { tool in
                use.used[tool.pid] != nil && tool.pid != getpid() && (refusal != nil || Self.imageTools.contains(tool.name))
            }
            guard let holder else { return }
            // Without hdiutil its helper never ends. Others can still be at work for a moment.
            let isHelper = holder.name == "diskimages-helper"
            if refusal != nil || ContinuousClock.now >= deadline || isHelper && !use.running.contains(where: { $0.name == "hdiutil" }) {
                let step = isHelper ? "It was left behind when a compact was stopped. To end it: kill -9 \(holder.pid)"
                    : "Wait until it ends, or quit it."
                let reason = refusal.map { describe($0) + "\n" } ?? ""
                throw CommandError(reason + "\(holder.name) (PID \(holder.pid)) still has \(image) open. \(step)", exitCode: 75)
            }
            usleep(200_000)
        }
    }

    private func finishCompact(_ journal: MountOperation?, mounted: [ManagedMount], config: StorageConfig) -> (problems: [String], notes: [String]) {
        journal.map { finishCompact($0, config: config) } ?? (mountAgain(mounted, config: config), [])
    }

    /// The work can take long, and the old size belongs to the image that we began with.
    private func requireSame(_ mount: ManagedMount, as inode: UInt64) throws {
        guard try StorageTransfer.info(mount.imagePath).map({ UInt64($0.st_ino) }) == inode else {
            throw CommandError("somebody replaced \(mount.imagePath) during the work. Its size was not changed.", exitCode: 78)
        }
    }

    private func putSizeBack(_ mount: ManagedMount, _ size: ImageSize) throws {
        try runOrThrow(DiskImageTool.growCommand(imagePath: mount.imagePath, to: size), timeoutSeconds: .infinity)
        let bytes = try DiskImageTool.capacity(of: mount.imagePath)
        // After a kill in the middle, hdiutil can make the image larger. Its volume still gets the old size.
        guard bytes >= size.bytes else {
            throw CommandError("\(mount.imagePath) has \(bytes) bytes, expected \(size.bytes)", exitCode: 74)
        }
    }

    private func mountAgain(_ mounts: [ManagedMount], config: StorageConfig) -> [String] {
        var problems: [String] = []
        for mount in mounts {
            do { _ = try self.mount(managedMount: mount, config: config, dryRun: false, rollback: nil) }
            catch { problems.append("\(mount.id) is not mounted: \(describe(error))") }
        }
        return problems.isEmpty ? [] : problems + ["Run macos-offload mounts repair to mount it again."]
    }

    /// Gives each image its old size, and mounts what was mounted before. Also after a stop at any
    /// point, and more than once. The journal stays while an image is too small, so that nobody
    /// attaches that one. `problems` is what did not work.
    func finishCompact(_ journal: MountOperation, config: StorageConfig) -> (problems: [String], notes: [String]) {
        var journal = journal
        var problems: [String] = []
        var notes: [String] = []
        let mounts = Components.mounts(ids: journal.ids, config: config)
        for mount in mounts where !journal.completed.contains(mount.id) {
            do {
                guard let size = journal.sizes?[mount.id] else { throw CommandError("no saved size") }
                let image = try requireDetached(mount, config: config)
                guard UInt64(image.st_ino) == journal.images?[mount.id] else {
                    notes.append("\(mount.id) has another image than before, because \(mount.imagePath) was replaced. Its size was not changed.")
                    try journal.record(mount.id, config: config)
                    continue
                }
                try requireNobodyHasOpen(mount, config: config)
                let wasSmall = try DiskImageTool.capacity(of: mount.imagePath) < size.bytes
                var refusal: Error?
                // A killed resize can leave an image with its old size and a small volume in it. Growing
                // such an image does nothing, so it gets small first. Seen with diskutil and hdiutil.
                do { try savingOthers(config) { try runOrThrow(DiskImageTool.shrinkCommand(imagePath: mount.imagePath, from: size), timeoutSeconds: .infinity) } }
                catch where !wasSmall { refusal = error } catch {}
                try requireSame(mount, as: UInt64(image.st_ino))
                do { try savingOthers(config) { try putSizeBack(mount, size) } } catch {
                    guard try DiskImageTool.capacity(of: mount.imagePath) >= size.bytes else {
                        try requireNobodyHasOpen(mount, config: config, after: error)
                        throw error
                    }
                    refusal = refusal ?? error
                }
                // An image that macOS does not change works as before, and must not lock all the others.
                if let refusal {
                    // Unless somebody was in the way. Then the next try can work.
                    try requireNobodyHasOpen(mount, config: config, after: refusal)
                    notes.append("\(mount.id) can have less space than before, because macOS did not resize it: \(describe(refusal))\n"
                        + "To try again: macos-offload mounts compact --detach --only \(mount.id)")
                }
                try journal.record(mount.id, config: config)
            } catch {
                problems.append("\(mount.id) does not have its old size yet: \(describe(error))")
            }
        }
        if problems.isEmpty {
            do { try journal.finish(config) } catch { problems.append(describe(error)) }
        }
        if !problems.isEmpty {
            problems.append("Run macos-offload mounts recover --root \(config.root.shellQuoted) --home \(config.home.shellQuoted)")
        }
        let ready = mounts.filter { journal.completed.contains($0.id) && journal.priorMounts.contains($0.id) }
        return (problems + mountAgain(ready, config: config), notes)
    }

    private func requireIdle(_ mounts: [ManagedMount], table: [MountEntry], config: StorageConfig) throws {
        let installed = try ManagedMounts.installed(config: config, fileManager: fileManager)
        let prep = preparation(config, mounts: installed)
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
