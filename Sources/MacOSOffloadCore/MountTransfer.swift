import Darwin
import Foundation

extension MountActions {
    private func requireIdle(_ config: StorageConfig, moving ids: [String]) throws {
        try StorageTransfer.requireIdle(runner)
        try EjectPreparation(runner: runner).requireIdleTools(ids, home: config.home)
        let prep = preparation(config, mounts: try ManagedMounts.installed(config: config))
        try requireShutdown(prep, moving: ids, config)
    }

    /// Running simulators use other components too. A set that does not move is only looked at,
    /// so it can be the user's own link.
    private func requireShutdown(_ prep: EjectPreparation, moving ids: [String], _ config: StorageConfig) throws {
        for set in Components.mounts(ids: ["devices", "test-devices"], config: config) {
            if ids.contains(set.id) { try StorageTransfer.checkPath(set.mountPoint, below: config.home) }
            var isFolder: ObjCBool = false
            guard fileManager.fileExists(atPath: set.mountPoint, isDirectory: &isFolder), isFolder.boolValue else { continue }
            try prep.requireShutdown(at: set.mountPoint)
        }
    }

    /// Resolve identity without writing a first-install record. Capture every source
    /// before the first move so later components cannot fail preflight halfway through.
    func installWithData(
        config given: StorageConfig, selection: Selection, policy: LocalDataPolicy,
        agent: String, agentWasLoaded: Bool? = nil, dryRun: Bool, committed: () -> Void = {},
        finish: () throws -> [String]
    ) throws -> [String] {
        let config = dryRun ? given : try resolvedConfig(given)
        let mounts = Components.mounts(ids: selection.ids, config: config)
        let table = try state.mounts()
        _ = try state.attachments()
        var sources: [ManagedMount] = []
        for mount in mounts {
            let path = mount.mountPoint
            try StorageTransfer.checkPath(path, below: config.home)
            if mount.readOnlyRuntime {
                try StorageTransfer.checkPath(config.runtimeInstallers, below: config.root)
                guard try StorageTransfer.info(mount.imagePath).map({ $0.st_mode & S_IFMT == S_IFREG }) == true else {
                    throw CommandError("supply the Apple runtime DMG at \(mount.imagePath) first", exitCode: 78)
                }
            } else {
                try StorageTransfer.checkPath(mount.imagePath, below: config.root)
            }
            guard !PathMatching.isDescendant(config.root, of: path), !PathMatching.same(config.root, path),
                  !PathMatching.isDescendant(path, of: config.xcodeRoot) else {
                throw CommandError("managed folder overlaps storage: \(path)")
            }
            if table.entry(at: path) != nil {
                // Leave dead attachments to the mount engine, which probes them.
                continue
            }
            guard table.nested(under: path).isEmpty else {
                throw CommandError("nested mounts: \(path)", exitCode: 78)
            }
            if try StorageTransfer.info(path) != nil, try !StorageTransfer.entries(path).isEmpty {
                guard !mount.readOnlyRuntime else { throw CommandError("runtime image mount folder must be empty", exitCode: 78) }
                sources.append(mount)
            }
        }
        if !sources.isEmpty, policy == .requireChoice {
            throw CommandError("local data in \(sources.map(\.mountPoint).joined(separator: ", ")). Choose --migrate to copy it into empty images or --backup-only to keep it in UserBackups.", exitCode: 64)
        }
        var actions: [String] = []
        if !dryRun || fileManager.fileExists(atPath: config.root) {
            try StorageTransfer.checkAPFS(config.root)
        }
        guard !sources.isEmpty else {
            actions += try reconcileLocked(config: given, dryRun: dryRun, createImages: true, selection: selection, finish: finish)
            return actions + removeLeftovers(of: mounts, config: config, dryRun: dryRun)
        }
        try requireIdle(config, moving: sources.map(\.id))
        var bytes: Int64 = 0
        for mount in sources {
            let size = try StorageTransfer.measure(mount.mountPoint)
            bytes += size.bytes
            actions += StorageTransfer.skipNote(size.skipped, in: mount.id)
        }
        let needed = bytes * (policy == .migrate ? 2 : 1) + Int64(mounts.count) * 64 * 1024 * 1024
        try StorageTransfer.checkSpace(needed: needed, available: SpaceReserve.volumeFreeBytes(at: config.root), path: config.root)
        try StorageTransfer.checkPath(config.mountUserBackupRoot, below: config.root)
        let uuid = try detectVolume(of: config.root).uuid
        let previous = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager)
        var journal = try MountOperation(kind: .install, config: config, uuid: uuid, previous: previous, mounts: mounts, table: table,
                                         replacementAgent: Data(agent.utf8))
        for mount in sources {
            actions.append("Verify backup of \(mount.id) at \(journal.backup(mount, config: config))")
            if policy == .migrate { actions.append("Verify migration of \(mount.id) into its empty image") }
        }
        if dryRun {
            return try actions + reconcileLocked(config: given, dryRun: true, createImages: true, selection: selection, finish: finish)
        }
        try journal.save(config)
        var cleared: [String] = []
        var growth: [String] = []
        var speed = CopySpeed()
        do {
            for mount in sources {
                let path = mount.mountPoint
                let backup = journal.backup(mount, config: config)
                let stage = journal.stage(mount)
                guard let inode = try StorageTransfer.info(path)?.st_ino else { throw CommandError("source disappeared: \(path)") }
                journal.staged[mount.id] = inode
                try journal.save(config)
                try fileManager.createDirectory(atPath: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                report("Copy", mount, "to the SSD", of: sources)
                speed = try speed + savingOthers(config) { try StorageTransfer.copy(path, to: backup) }
                try "id=\(mount.id)\nmountPoint=\(path)\nbackup=\(backup)\n".write(toFile: backup + ".manifest", atomically: true, encoding: .utf8)
                try requireIdle(config, moving: [mount.id])
                let current = try state.mounts()
                guard current.entry(at: path) == nil, current.nested(under: path).isEmpty,
                      try StorageTransfer.info(path)?.st_ino == inode else { throw CommandError("source changed: \(path)") }
                try StorageTransfer.renameExclusive(path, stage)
                try savingOthers(config) { try StorageTransfer.verify(stage, backup) }
                try journal.record(mount.id, config: config)
            }
            actions += try reconcileLocked(config: given, dryRun: false, createImages: true, selection: selection) {
                for mount in sources {
                    let backup = journal.backup(mount, config: config)
                    if policy == .migrate {
                        _ = try verifiedMountedIDs(mounts: [mount])
                        if try clearOldCopy(in: mount, backup: backup) {
                            cleared.append("Replaced the copy that was already in the \(mount.id) image. The new copy has all of its files")
                        }
                        report("Fill the image of", mount, "from that copy", of: sources)
                        _ = try savingOthers(config) { try StorageTransfer.copy(backup, to: mount.mountPoint, intoImage: true) }
                        try SystemVolumeSyncer().sync(mountPoint: mount.mountPoint)
                        _ = try verifiedMountedIDs(mounts: [mount])
                    }
                    let stage = journal.stage(mount)
                    try savingOthers(config) { try StorageTransfer.verify(stage, backup) }
                    let copy = policy == .migrate ? mount.mountPoint : backup
                    if let note = StorageTransfer.growthNote(mount.id, source: stage, copy: copy) { growth.append(note) }
                }
                try SystemVolumeSyncer().sync(mountPoint: config.root)
                // From here on the agent can stop, so recovery has to know about it.
                journal.agentWasLoaded = agentWasLoaded
                try journal.save(config)
                return try finish()
            }
            actions += cleared + growth
            if let line = speed.line { actions.append(line) }
            try journal.finish(config)
            committed()
        } catch {
            try failAndUndo(error, journal, config, advice: policy == .migrate
                ? "Then run the same command again. It replaces the files in an image if your local folder has all of them. If an image holds anything else, --migrate stops. Use --backup-only to mount that image as it is and keep the local files in UserBackups." : nil)
        }
        return actions + removeLeftovers(of: mounts, config: config, dryRun: false)
    }

    /// Local folders that an operation moved aside, by the backup that holds their files.
    /// A staged copy of a failed restore has no backup.
    func leftovers(of mount: ManagedMount, config: StorageConfig) -> [(path: String, backup: String?)] {
        let folder = (mount.mountPoint as NSString).deletingLastPathComponent
        let prefix = (mount.mountPoint as NSString).lastPathComponent + ".offload-"
        return ((try? fileManager.contentsOfDirectory(atPath: folder)) ?? []).sorted().compactMap { name in
            guard name.hasPrefix(prefix), let token = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return nil }
            let backup = config.mountUserBackupRoot + "/" + token.uuidString + "/" + mount.id
            let held = (try? StorageTransfer.info(backup))?.map { $0.st_mode & S_IFMT == S_IFDIR } == true
            return (folder + "/" + name, held ? backup : nil)
        }
    }

    /// Free the local disk once an operation is committed. Remove a folder only if its backup
    /// still holds every file in it. Never remove backups or images.
    private func removeLeftovers(of mounts: [ManagedMount], config: StorageConfig, dryRun: Bool) -> [String] {
        var actions: [String] = []
        for mount in mounts {
            for case let (stage, backup?) in leftovers(of: mount, config: config) {
                if dryRun { actions.append("Remove the old local copy at \(stage) if its backup is complete"); continue }
                do {
                    try StorageTransfer.checkPath(stage, below: config.home)
                    try StorageTransfer.checkPath(backup, below: config.root)
                    let current = try state.mounts()
                    guard current.entry(at: stage) == nil, current.nested(under: stage).isEmpty else { throw CommandError("a volume is mounted there") }
                    guard try StorageTransfer.isContained(stage, in: backup) else { throw CommandError("it differs from its backup at \(backup)") }
                    try StorageTransfer.removeTree(stage, using: fileManager)
                } catch {
                    actions.append("Warning: the old local copy at \(stage) still uses space on this Mac: \(describe(error)). Run mounts repair to try again, or compare it with the backup and delete it yourself.")
                }
            }
        }
        return actions
    }

    /// A stopped migration leaves part of its copy in the image, and a restore leaves all of it.
    /// Empty the image only if the backup just made from the local folder holds everything in it,
    /// so that the new copy brings all of it back. An older backup is not enough: its files are
    /// not in the local folder, so they would no longer be in the folder in use.
    private func clearOldCopy(in mount: ManagedMount, backup: String) throws -> Bool {
        let names = try StorageTransfer.entries(mount.mountPoint, image: true)
        guard !names.isEmpty, try StorageTransfer.isContained(mount.mountPoint, in: backup, unfinished: true, image: true) else { return false }
        for name in names { try StorageTransfer.removeTree(mount.mountPoint + "/" + name) }
        return true
    }

    func beginRemoval(config: StorageConfig, ids: [String]?, unload: Bool = false, dryRun: Bool) throws -> MountOperation? {
        try MountOperation.requireClear(config)
        guard !dryRun, let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) else { return nil }
        let verified = try uninstallConfig(config, dryRun: false)
        let selected = try ids ?? Components.installedIDs(saved: saved)
        let mounts = Components.mounts(ids: selected, config: verified)
        if mounts.contains(where: \.isRuntime) {
            let prep = preparation(verified, mounts: mounts)
            try requireShutdown(prep, moving: selected, verified)
        }
        var journal = try MountOperation(kind: .uninstall, config: verified, uuid: saved.volumeUUID,
                                         previous: saved, mounts: mounts, table: state.mounts(), components: selected)
        if unload { journal.agentWasLoaded = try agentIsLoaded(config: config) }
        try journal.save(config)
        return journal
    }

    public func restore(
        config given: StorageConfig, only: [String]? = nil, unload: Bool = false, leaveOnSSD: Bool = false, dryRun: Bool,
        freeBytes: (String) throws -> Int64 = SpaceReserve.volumeFreeBytes
    ) throws -> [String] {
        func work() throws -> [String] {
            try MountOperation.requireClear(given)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
                throw try notInstalled(given)
            }
            let config = try resolvedConfig(given)
            try StorageTransfer.checkAPFS(config.root)
            let installed = try Components.installedIDs(saved: saved)
            let ids = only ?? installed
            guard !ids.isEmpty, Set(ids).isSubset(of: installed) else {
                throw CommandError("restore requires installed components", exitCode: 64)
            }
            let remaining = installed.filter { !ids.contains($0) }
            guard remaining.isEmpty || !unload else { throw CommandError("--unload requires a full restore", exitCode: 64) }
            if remaining.isEmpty, !unload, try agentIsLoaded(config: config) {
                throw CommandError("use mounts restore --unload to stop the installed agent", exitCode: 78)
            }
            // Checked again after the copy, which gives the user time to open the application.
            func requireRestorable() throws {
                try requireIdle(config, moving: ids)
                if !dryRun, remaining.isEmpty || ids.contains("xcode-apps") {
                    try XcodesSettings(config: config, runner: runner).requireRemovable()
                }
            }
            let mounts = Components.mounts(ids: ids, config: config).detachOrder
            let table = try state.mounts()
            _ = try verifiedMountedIDs(mounts: mounts)
            try requireRestorable()
            var plans = try staysOnSSD(ids, config: config, saved: saved, whole: remaining.isEmpty, accepted: leaveOnSSD, dryRun: dryRun)
            var required: Int64 = 64 * 1024 * 1024
            for mount in mounts {
                try StorageTransfer.checkPath(mount.mountPoint, below: config.home)
                guard table.nested(under: mount.mountPoint).isEmpty else { throw CommandError("nested mount: \(mount.mountPoint)") }
                if mount.readOnlyRuntime { plans.append("Detach the read-only runtime and keep its installer on the SSD"); continue }
                let size = try StorageTransfer.measure(mount.mountPoint, image: true)
                required += size.bytes
                plans += StorageTransfer.skipNote(size.skipped, in: mount.id)
                plans.append("Verify restored copy of \(mount.id) before replacing the empty local folder at \(mount.mountPoint)")
            }
            try StorageTransfer.checkSpace(needed: required, available: freeBytes(config.home), path: config.home)
            plans.insert("Restore requires \(required) bytes including headroom", at: 0)
            if dryRun {
                let gone = removeCommands(ids, whole: remaining.isEmpty, config: given, dryRun: true)
                return plans + gone.lines + gone.advice
            }
            var journal = try MountOperation(kind: .restore, config: config, uuid: saved.volumeUUID,
                                             previous: saved, mounts: mounts, table: table, components: ids)
            try journal.save(config)
            do {
                for mount in mounts where !mount.readOnlyRuntime {
                    let stage = journal.stage(mount)
                    try fileManager.createDirectory(atPath: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    journal.staged[mount.id] = try StorageTransfer.info(stage)?.st_ino
                    try journal.save(config)
                    report("Copy", mount, "to this Mac", of: mounts.filter { !$0.readOnlyRuntime })
                    _ = try savingOthers(config) { try StorageTransfer.copy(mount.mountPoint, to: stage, fromImage: true) }
                    if let note = StorageTransfer.growthNote(mount.id, source: mount.mountPoint, copy: stage) { plans.append(note) }
                }
                try requireRestorable()
                _ = try verifiedMountedIDs(mounts: mounts)
                for mount in mounts {
                    if mount.readOnlyRuntime {
                        plans += try unmount(managedMount: mount, dryRun: false)
                        try journal.record(mount.id, config: config)
                        continue
                    }
                    let path = mount.mountPoint
                    let stage = journal.stage(mount)
                    report("Compare", mount, "with its copy", of: mounts.filter { !$0.readOnlyRuntime })
                    try savingOthers(config) { try StorageTransfer.verify(path, stage, fromImage: true) }
                    plans += try unmount(managedMount: mount, dryRun: false)
                    try StorageTransfer.publish(stage, at: path)
                    try journal.record(mount.id, config: config)
                }
                if remaining.isEmpty {
                    if unload {
                        journal.agentWasLoaded = try agentIsLoaded(config: config)
                        try journal.save(config)
                    }
                    plans += try uninstallLocked(config: config, scope: .user, unload: unload, dryRun: false, alreadyDetached: true)
                } else {
                    if ids.contains("xcode-apps") {
                        plans += try XcodesSettings(config: config, runner: runner).remove(dryRun: false)
                    }
                    // An image that was copied back only holds an old copy. Nothing else came back.
                    let notCopied = ids.filter { id in !mounts.contains { $0.id == id && !$0.readOnlyRuntime } }
                    let left = (saved.leftOnSSD ?? [:]).merging(leftBehind(notCopied, config, saved)) { $1 }
                    let updated = saved.with(components: remaining, profile: nil).with(pinned: (saved.pinned ?? []) + ids).with(leftOnSSD: left)
                    try MountLifecycleFiles.write(configuration: updated, config: config, fileManager: fileManager)
                    let verified = try verifiedMountedIDs(mounts: Components.mounts(ids: remaining, config: config))
                    try writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(state: .ready, rootPath: config.root,
                        volumeUUID: saved.volumeUUID, mountedIDs: verified), config: config)
                }
                try journal.finish(config)
                let gone = removeCommands(ids, whole: remaining.isEmpty, config: given, dryRun: false)
                plans += gone.lines + gone.advice
            } catch {
                try failAndUndo(error, journal, config)
            }
            return plans
        }
        func workWithoutOldAgents() throws -> [String] {
            let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager)
            let installed = try saved.map { try Components.installedIDs(saved: $0) } ?? []
            guard let only, !Set(installed).isSubset(of: only) else { return try retiringLegacyAgents(given, dryRun: dryRun, work) }
            try requireNoLegacyAgents(given)
            return try work()
        }
        return try dryRun ? workWithoutOldAgents()
            : MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: workWithoutOldAgents)
    }

    private func failAndUndo(_ failure: Error, _ journal: MountOperation, _ config: StorageConfig,
                             advice: String? = nil) throws -> Never {
        var message = describe(failure)
        do {
            let actions = try undo(journal, config)
            message += "\n" + actions.joined(separator: "\n")
        } catch {
            message += "\nRecovery incomplete: \(describe(error)). Run mounts recover with the same root and home. Journal: \(MountOperation.path(config))"
        }
        if let advice { message += "\n" + advice }
        throw CommandError(message, exitCode: (failure as? CommandError)?.exitCode ?? 74)
    }

    /// A stopped compact changed nothing that the user chose, so repair ends it too.
    func recoverCompact(_ config: StorageConfig, dryRun: Bool) throws -> [String] {
        guard try StorageTransfer.info(MountOperation.path(config)) != nil,
              let journal = try? MountOperation.load(config, relocatedRoot: relocatedRoot), journal.kind == .compact else { return [] }
        return try recoverLocked(config, dryRun: dryRun)
    }

    private func recoverLocked(_ config: StorageConfig, dryRun: Bool) throws -> [String] {
        let journal = try MountOperation.load(config, relocatedRoot: relocatedRoot)
        var plans = ["Undo interrupted \(journal.kind.rawValue) for \(journal.ids.joined(separator: ", "))"]
        if !journal.completed.isEmpty {
            plans.append("Recorded completed steps for \(journal.completed.joined(separator: ", "))")
        }
        let found = try relocatedRoot(saved: journal.identity)
        // An image can be attached under a name that the disk had before.
        let target = withEarlierRoots(config.replacingRoot(found ?? journal.root), volumeUUID: journal.volumeUUID)
        if found == nil, try StorageTransfer.info(target.root) == nil {
            // The local folders of an install were only moved aside on this Mac.
            guard journal.kind == .install else {
                throw CommandError("The SSD is not connected. Connect the SSD to undo the interrupted \(journal.kind.rawValue).", exitCode: 69)
            }
            plans.append("The SSD is not connected. Put the local folders back without the SSD")
            try requireNothingAttached(journal, target)
            if dryRun { return plans }
            try requireIdle(target, moving: journal.ids)
            return try plans + undo(journal, target, withoutDisk: true)
        }
        guard try detectVolume(of: target.root).uuid.caseInsensitiveCompare(journal.volumeUUID) == .orderedSame else {
            throw CommandError("recovery volume UUID mismatch", exitCode: 78)
        }
        if dryRun { return plans }
        if journal.kind != .compact { try requireIdle(target, moving: journal.ids) }
        return try plans + undo(journal, target)
    }

    public func recover(config: StorageConfig, dryRun: Bool) throws -> [String] {
        func workAndResume() throws -> [String] {
            // An eject has no journal.
            let onlyAgents = try StorageTransfer.info(MountOperation.path(config)) == nil && !resumeLegacyAgents(config, dryRun: true).isEmpty
            return try (onlyAgents ? [] : recoverLocked(config, dryRun: dryRun)) + resumeLegacyAgents(config, dryRun: dryRun)
        }
        return try dryRun ? workAndResume() : MountLifecycleFiles.withLock(config: config, fileManager: fileManager, operation: workAndResume)
    }

    private func requireNothingAttached(_ journal: MountOperation, _ config: StorageConfig) throws {
        let table = try state.mounts()
        let attached = try state.attachments()
        for mount in Components.mounts(ids: journal.ids, config: config) {
            guard table.entry(at: mount.mountPoint) == nil, attached.attachments(of: mount.imagePath).isEmpty else {
                throw CommandError("\(mount.id) is still attached. Connect the SSD, or restart the Mac, and try again.", exitCode: 75)
            }
        }
    }

    /// Files that somebody wrote to the folder after the original was moved aside. They stay on
    /// this Mac under a name of their own.
    private func setAside(_ path: String) throws -> String? {
        guard try StorageTransfer.info(path) != nil, try !StorageTransfer.entries(path).isEmpty else { return nil }
        let aside = path + ".new-" + UUID().uuidString
        try StorageTransfer.renameExclusive(path, aside)
        return "Your original folder is back at \(path). Files that were added there meanwhile are now in \(aside). Compare the two and delete what you do not need."
    }

    private func undo(_ journal: MountOperation, _ config: StorageConfig, withoutDisk: Bool = false) throws -> [String] {
        try StorageTransfer.checkPath(config.home + "/Library/LaunchAgents", below: config.home)
        if let current = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) {
            let expectedRoot = journal.previous?.rootPath ?? journal.root
            guard current.volumeUUID.caseInsensitiveCompare(journal.volumeUUID) == .orderedSame,
                  PathMatching.same(current.rootPath, expectedRoot) else {
                throw CommandError("installation changed during recovery. Check the saved root and volume UUID.", exitCode: 78)
            }
        }
        if journal.kind == .compact {
            let end = finishCompact(journal, config: config)
            guard end.problems.isEmpty else { throw CommandError((end.problems + end.notes).joined(separator: "\n"), exitCode: 75) }
            return end.notes.isEmpty ? ["The images have their old size again."] : end.notes
        }
        let mounts = Components.mounts(ids: journal.ids, config: config)
        var notes: [String] = []
        var failures: [String] = []
        for mount in mounts.reversed() {
            do {
                let path = mount.mountPoint
                let stage = journal.stage(mount)
                try StorageTransfer.checkPath(path, below: config.home)
                if journal.kind == .install, !journal.priorMounts.contains(mount.id) {
                    if try state.mounts().entry(at: path) != nil {
                        _ = try unmount(managedMount: mount, dryRun: false)
                    }
                    if let original = journal.staged[mount.id] {
                        if try StorageTransfer.info(path)?.st_ino == original { continue }
                        guard try StorageTransfer.info(stage)?.st_ino == original else {
                            throw CommandError("original missing or changed: \(stage)")
                        }
                        let note = try setAside(path)
                        try StorageTransfer.publish(stage, at: path)
                        if let note { notes.append(note) }
                    }
                } else if journal.kind == .restore, let inode = journal.staged[mount.id] {
                    if try state.mounts().entry(at: path) == nil, try StorageTransfer.info(path)?.st_ino == inode {
                        try StorageTransfer.renameExclusive(path, stage)
                    }
                    if try StorageTransfer.info(stage) != nil {
                        notes.append("Retained restore staging directory: \(stage)")
                    }
                }
            } catch {
                // A busy image must not strand unrelated local folders.
                failures.append("\(mount.id): \(describe(error))")
            }
        }
        if journal.kind == .install {
            let copies = mounts.map { journal.backup($0, config: config) }.filter(fileManager.fileExists)
            if !copies.isEmpty {
                notes.append("The backup of this attempt stays on the SSD: \(copies.joined(separator: ", ")). Delete it yourself after you check that your local folders are complete.")
            }
        }
        if withoutDisk { notes.append("Backups and new images of this attempt stay on the SSD. A later install uses the images again.") }
        guard failures.isEmpty else { throw CommandError((failures + notes).joined(separator: "\n")) }
        if let previous = journal.previous {
            try MountLifecycleFiles.write(configuration: previous, config: config, fileManager: fileManager)
        } else {
            try unlinkRecord(config.mountStatePath)
            try unlinkRecord(config.mountConfigurationPath)
        }
        if let agent = journal.agent {
            let url = URL(fileURLWithPath: config.mountUserLaunchAgentPath)
            let current = fileManager.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            if current != agent {
                guard current == nil || current == journal.replacementAgent else {
                    throw CommandError("agent changed during recovery: \(url.path)")
                }
                // Stop it first. After another interruption nobody could tell which file it came from.
                if journal.agentWasLoaded != nil { try stopAgent(config: config) }
                try agent.write(to: url, options: current == nil ? .withoutOverwriting : .atomic)
                try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
                notes.append(journal.agentWasLoaded == nil
                    ? "Restored agent file. If previously loaded, run mounts repair --load to restart it." : "Restored agent file.")
            } else if journal.kind == .install, journal.agentWasLoaded == false {
                try stopAgent(config: config)
            }
        } else if journal.kind == .install, fileManager.fileExists(atPath: config.mountUserLaunchAgentPath) {
            // This operation wrote the file. A login may have started it since.
            try stopAgent(config: config)
            try unlinkRecord(config.mountUserLaunchAgentPath)
            if journal.previous != nil, journal.agentWasLoaded != false { notes.append(Self.lostAgentFile) }
        }
        if journal.previous != nil, journal.kind != .install, !journal.priorMounts.isEmpty {
            let prior = Components.mounts(ids: journal.priorMounts, config: config)
            for mount in prior {
                _ = try self.mount(managedMount: mount, config: config, dryRun: false, rollback: nil)
            }
            _ = try verifiedMountedIDs(mounts: prior)
        }
        if let previous = journal.previous {
            let original = Components.mounts(ids: try Components.installedIDs(saved: previous), config: config)
            let verified = try? verifiedMountedIDs(mounts: original)
            let failed: MountLifecycleState = withoutDisk ? .waitingForVolume : .failed
            let advice = withoutDisk ? "\(Self.rootUnavailable): \(config.root)" : "Run mounts repair to reconnect the previous installation."
            try writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(state: verified == nil ? failed : .ready,
                rootPath: config.root, volumeUUID: previous.volumeUUID, mountedIDs: verified ?? [],
                lastError: verified == nil ? advice : nil), config: config)
        }
        try journal.finish(config)
        // The agent refuses to work while a journal exists, so start it last.
        if journal.agentWasLoaded == true {
            if journal.agent != nil {
                notes += restartPreviousAgent(config: config)
            } else if journal.kind != .install, (try? agentIsLoaded(config: config)) != true {
                notes.append(Self.lostAgentFile)
            }
        }
        return ["Rolled back \(journal.kind.rawValue)."] + notes
    }
}
