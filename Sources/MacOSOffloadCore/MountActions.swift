import Darwin
import Foundation
import OSLog

public struct MountStatusReport: Codable, Equatable, Sendable {
    public let checks: [DoctorCheck]
    public let lifecycle: MountLifecycleSnapshot?
    /// Every component of this version, with whether this install has it.
    public let components: [ComponentStatus]?
    public internal(set) var space: StorageSpace?
    /// Only in a detailed report.
    public internal(set) var usage: SSDUsage?

    public var isOffline: Bool {
        checks.contains { $0.status == .offline }
    }

    public var exitCode: Int32 {
        isOffline ? 69 : passed ? 0 : 1
    }

    public var passed: Bool {
        checks.allSatisfy { $0.status != .fail && $0.status != .offline }
            && lifecycle.map { $0.state == .ready } != false
    }

    public var failureCount: Int {
        checks.filter { $0.status == .fail }.count
            + (lifecycle.map { $0.state == .ready || isOffline ? 0 : 1 } ?? 0)
    }

    public init(checks: [DoctorCheck], lifecycle: MountLifecycleSnapshot? = nil, components: [ComponentStatus]? = nil) {
        self.checks = checks
        self.lifecycle = lifecycle
        self.components = components
    }
}

public struct MountActions {
    /// Mode of a mount folder while nothing is mounted on it. Read-only, so that tools fail
    /// cleanly when the disk is unplugged, not fill the internal disk with stray data.
    static let lockedMode = 0o555

    let runner: CommandRunning
    let fileManager: FileManager
    let state: MountStateReading
    let images: DiskImageTool
    private let releaser: ImageReleasing
    let release: ManagedRelease
    let reserve: SpaceReserve
    let probe: MountProbing
    let logger = Logger(subsystem: "io.github.rudironsoni.macos-offload", category: "mount-agent")
    /// The used bytes of the volume at a mount point. Nil when none is mounted there.
    var volumeUse: @Sendable (String) -> Int64? = VolumeUse.used
    var writeProbe: @Sendable (MountEntry) throws -> Void = WriteProbe.run
    /// The settings of the user who installs. Only `install` reads them.
    var environment = ProcessInfo.processInfo.environment
    /// Seconds to try again when macOS does not let go of an image or of the SSD.
    var ejectPatience: TimeInterval = 10
    /// Seconds that `macos-offload eject` waits for macOS while no program that it can see is in the way.
    var systemPatience: TimeInterval = 120
    /// macOS prepares a runtime once as root, for minutes, and nobody can use or stop that work.
    var preparationPatience: TimeInterval = 1200
    /// Other volumes on the disk of this device. Only tests set it.
    var diskSiblings: @Sendable (String, [MountEntry]) -> [MountEntry] = { DiskFamily.siblings(of: $0, in: $1) }
    var diskExit: DiskExiting
    /// Where this Mac has its Xcodes.
    var xcodes = XcodePlaces()
    /// The home folder whose runtimes Apple's simulator service reads.
    var serviceHome = NSHomeDirectory()
    /// Called for each mount that was cut off by force because its disk is gone.
    var onForcedRelease: (@Sendable (DiskImageAttachment) -> Void)?
    /// Called before each long copy.
    public var onStep: (@Sendable (String) -> Void)?
    var syncer: VolumeSyncing = SystemVolumeSyncer()
    /// How often the images that stay mounted are saved during long work.
    var saveInterval: TimeInterval = 1
    /// Whether the user wants to stop, while Ctrl-C is held.
    var isStopped: @Sendable () -> Bool = { InterruptHold.isPending }

    public init(
        runner: CommandRunning = SystemCommandRunner(),
        fileManager: FileManager = .default,
        state: MountStateReading? = nil,
        reserve: SpaceReserve = SpaceReserve(),
        probe: MountProbing? = nil
    ) {
        let probe = probe ?? MountProbeFactory.matching(runner)
        self.probe = probe
        self.runner = runner
        self.fileManager = fileManager
        let state = state ?? MountStateFactory.matching(runner)
        self.state = state
        let images = DiskImageTool(runner: runner)
        self.images = images
        let releaser = ImageReleaseFactory.matching(runner, state: state, images: images)
        self.releaser = releaser
        self.release = ManagedRelease(state: state, releaser: releaser, probe: probe)
        self.reserve = reserve
        diskExit = DiskExitFactory.matching(runner)
    }

    public func install(
        config: StorageConfig,
        toolPath: String,
        scope: LaunchdScope,
        load: Bool,
        dryRun: Bool,
        components request: ComponentRequest = .none,
        localData: LocalDataPolicy = .requireChoice,
        beforeCommit: @escaping () throws -> [String] = { [] },
        rollbackSetup: (() throws -> Void)? = nil
    ) throws -> [String] {
        if scope == .system {
            throw CommandError(
                "system mounts are retired because CoreSimulator system paths must remain on the internal volume",
                exitCode: 78
            )
        }
        if scope == .all, try legacySystemIsActive(config: config) {
            throw CommandError(
                "legacy system mounts are still active; retire them with mounts uninstall --scope system --unload --on-reboot, then restart",
                exitCode: 78
            )
        }
        let work = {
            let resumed = try recoverCompact(config, dryRun: dryRun)
            if dryRun, !resumed.isEmpty { return resumed + ["Then run mounts repair again to see the rest of the plan"] }
            try MountOperation.requireClear(config)
            try StorageTransfer.checkPath(config.home + "/Library/LaunchAgents", below: config.home)
            let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
            let plan = try installTarget(request, config: config, installed: saved?.components ?? [])
            // A new list without them would make everybody forget images that are still attached.
            if let missing = try missingSavedState(config), !Set(missing.images.map(\.id)).isSubset(of: plan.target) { throw missing.error }
            // Without a saved install, repair would install the default components, not the chosen ones.
            let next = saved == nil ? "the same macos-offload command again" : "macos-offload mounts repair --load"
            for mount in Components.mounts(ids: plan.target, config: config) {
                try Components.refuseLink(at: mount.mountPoint, below: config.home, thenRun: next)
            }
            try Components.requireSupported(plan.target)
            let selection = Selection(ids: plan.target, profile: request.profile?.rawValue, pinned: request.except)
            let scripted = try scriptConfig(config)
            let agent = MountLaunchdTemplates(config: scripted, toolPath: toolPath).userAgentPlist
            let launchers = ToolLaunchers(config: scripted, ids: plan.target,
                                          optional: Set(Components.all.filter { $0.tier == .standard }.map(\.id)).subtracting(request.named))
            var undo: [() throws -> Void] = []
            var agentNotes: [String] = []
            // With a journal, its recovery owns the agent. Otherwise the undo below does.
            var undoesAgent = false
            // Ctrl-C between the stop of the old agent and the start of the new one would leave
            // the agent off until the next login. Hold it until the agent, or its undo, is done.
            let interrupts = InterruptHold()
            defer { interrupts.release() }
            let wasLoaded = try load && !dryRun ? agentIsLoaded(config: config) : nil
            if !dryRun {
                let path = config.mountUserLaunchAgentPath
                let previous = try StorageTransfer.info(path) == nil ? nil : Data(contentsOf: URL(fileURLWithPath: path))
                undo.append {
                    guard undoesAgent else { return }
                    do {
                        let current = try StorageTransfer.info(path) == nil ? nil : Data(contentsOf: URL(fileURLWithPath: path))
                        guard current == previous || current == Data(agent.utf8) else { throw CommandError("\(path) changed meanwhile") }
                        if let previous {
                            if current != previous {
                                try previous.write(to: URL(fileURLWithPath: path), options: .atomic)
                                try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
                            }
                            if wasLoaded == true { agentNotes = restartPreviousAgent(config: config) }
                            if wasLoaded == false {
                                do { try stopAgent(config: config) }
                                catch { agentNotes = ["The agent still runs: \(describe(error))."] }
                            }
                        } else if current != nil {
                            if wasLoaded == true { agentNotes = [Self.lostAgentFile] }
                            if wasLoaded != nil {
                                do { try stopAgent(config: config) }
                                catch { agentNotes = ["The agent still runs: \(describe(error))."] }
                            }
                            guard try !agentIsLoaded(config: config) else { return }
                            try unlinkRecord(path)
                        }
                    } catch {
                        agentNotes = ["Could not restore the previous agent: \(describe(error)). Run mounts repair --load."]
                    }
                }
            }
            do {
                _ = try launchers.install(toolPath, dryRun: true, undo: &undo)
                return try resumed + plan.notes + installWithData(config: config, selection: selection, policy: localData, agent: agent,
                                                       agentWasLoaded: wasLoaded, dryRun: dryRun, committed: interrupts.release) {
                    let setup = try beforeCommit()
                    let scripts = try launchers.install(toolPath, dryRun: dryRun, undo: &undo)
                        + planHomebrewSettings(plan.target, config: config, dryRun: dryRun)
                    if load, !dryRun { interrupts.begin() }
                    undoesAgent = try StorageTransfer.info(MountOperation.path(config)) == nil
                    return try setup + scripts + installLaunchd(config: scripted, toolPath: toolPath, scope: scope, load: load, dryRun: dryRun)
                }
            } catch {
                var failure = error
                for revert in undo.reversed() { try? revert() }
                if !agentNotes.isEmpty {
                    failure = CommandError(([describe(error)] + agentNotes).joined(separator: "\n"),
                                           exitCode: (error as? CommandError)?.exitCode ?? 74)
                }
                do { try rollbackSetup?() }
                catch { throw CommandError("\(describe(failure)). Settings rollback failed: \(describe(error)). Run xcodes uninstall-profile.") }
                throw failure
            }
        }
        // Plan and publish under the same lock as agent reconciliation and removal.
        let retiring = { try retiringLegacyAgents(config, dryRun: dryRun, work) }
        return try dryRun ? retiring() : MountLifecycleFiles.withLock(config: config, fileManager: fileManager, operation: retiring)
    }

    public func repair(
        config: StorageConfig,
        toolPath: String,
        scope: LaunchdScope,
        load: Bool,
        dryRun: Bool,
        components request: ComponentRequest = .none,
        localData: LocalDataPolicy = .requireChoice
    ) throws -> [String] {
        try install(config: config, toolPath: toolPath, scope: scope, load: load, dryRun: dryRun, components: request, localData: localData)
    }

    /// The components an install or repair works on, and what to tell the user about it.
    ///
    /// - First install: what was asked for, or the default profile.
    /// - Existing install, nothing asked for: what is installed. An upgrade never adds a mount
    ///   by itself.
    /// - Existing install, something asked for: what is installed plus what was asked for.
    ///   Install never removes a component; that is `mounts uninstall --only`.
    public func componentPlan(_ request: ComponentRequest, config: StorageConfig) throws -> (target: [String], notes: [String]) {
        guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) else {
            return (try Components.select(request), [])
        }
        let current = try Components.installedIDs(saved: saved)
        guard !request.isEmpty else {
            return (current, [])
        }
        var requested = try Components.select(request)
        // Both runtime variants fill the same profile slot.
        if current.contains("runtime-image"), request.only == nil {
            requested.removeAll { $0 == "runtimes" }
        }
        let onDisk = request.except.filter(current.contains)
        let moveBack = onDisk.isEmpty ? [] : [
            "\(onDisk.joined(separator: ", ")) is already on the SSD. To move it back: macos-offload mounts restore --only \(onDisk.joined(separator: ","))"
        ]
        if request.profile == nil, request.only == nil {
            return (current, ["--except alone leaves an existing install unchanged. Use --profile default to add components."] + moveBack)
        }
        // A profile is not a request for something that the user keeps on this Mac.
        let pinned = request.only == nil ? requested.filter { saved.pinned?.contains($0) == true && !current.contains($0) } : []
        requested.removeAll(where: pinned.contains)
        let target = Components.all.map(\.id).filter { current.contains($0) || requested.contains($0) }
        try Components.validateVariants(target)
        let kept = current.filter { !requested.contains($0) }
        let notes = kept.isEmpty ? [] : [
            "\(kept.joined(separator: ", ")) stays installed. To remove it: macos-offload mounts uninstall --only \(kept.joined(separator: ","))"
        ]
        return (target, notes + moveBack + pinnedNotes(pinned, config: config, saved: saved, adding: target))
    }

    /// The components of one reconcile, and the profile name to save with them.
    struct Selection {
        let ids: [String]
        let profile: String?
        var pinned: [String] = []
    }

    public func reconcile(
        config: StorageConfig,
        dryRun: Bool,
        createImages: Bool = false
    ) throws -> [String] {
        let work = {
            try MountOperation.requireClear(config)
            // This saves the three of an old version. Never forget anything else that is there.
            if let missing = try missingSavedState(config), missing.isMoreThanClassic { throw missing.error }
            if !dryRun { try forgetDamage(config) }
            let actions = try reconcileLocked(config: config, dryRun: dryRun, createImages: createImages, selection: nil)
            if !dryRun { try requireFolders(config) }
            return actions
        }
        return try dryRun ? work() : MountLifecycleFiles.withLock(config: config, fileManager: fileManager, operation: work)
    }

    /// After the images are mounted, a folder that `prepareFolders` missed is still an error.
    func requireFolders(_ config: StorageConfig) throws {
        if let snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager),
           snapshot.state == .ready, let problem = snapshot.lastError {
            throw CommandError(problem, exitCode: 78)
        }
    }

    /// The agent and shims can outlive an uninstall. Check under the same lock so a
    /// queued wakeup cannot recreate a configuration or mount old images.
    func reconcileInstalled(config: StorageConfig) throws {
        if try MountLifecycleFiles.withLock(config: config, fileManager: fileManager, shared: true, operation: { isReady(config) }) { return }
        try MountLifecycleFiles.withLock(config: config, fileManager: fileManager) {
            try MountOperation.requireClear(config)
            guard try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) != nil else {
                return
            }
            _ = try reconcileLocked(config: config, dryRun: false, createImages: false, selection: nil)
        }
    }

    /// Everything is mounted from the right images and answers. Any doubt is false.
    private func isReady(_ config: StorageConfig) -> Bool {
        guard (try? MountOperation.requireClear(config)) != nil,
              let snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager),
              snapshot.state == .ready, snapshot.lastError == nil,
              let current = try? quickConfig(config),
              let mounts = try? ManagedMounts.installed(config: current, fileManager: fileManager),
              (try? verifiedMountedIDs(mounts: mounts)) != nil else { return false }
        return !mounts.contains { probe.isDead(mountPoint: $0.mountPoint) }
    }

    func reconcileLocked(
        config: StorageConfig,
        dryRun: Bool,
        createImages: Bool,
        selection: Selection?,
        finish: () throws -> [String] = { [] }
    ) throws -> [String] {
        let ids = try selection?.ids
            ?? Components.installedIDs(saved: MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager))
        try Components.requireSupported(ids)
        if dryRun {
            var actions = try reconcileUnlocked(
                config: config,
                mounts: Components.mounts(ids: ids, config: config),
                dryRun: true,
                createImages: createImages
            )
            let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
            actions += try prepareFolders(ids, config: config, saved: saved, create: createImages, dryRun: true).actions
            if createImages {
                actions.append(contentsOf: try reserve.ensure(config: config, dryRun: true, fileManager: fileManager))
            }
            return try actions + finish()
        }

        var rollback: AdditionRollback?
        var failures: [(mount: ManagedMount, error: Error)] = []
        var working: [String] = []
        // An install or repair stops at the first problem. The agent mounts what it can.
        let mountsWhatItCan = selection == nil && !createImages
        do {
            let isFirstInstall = try selection != nil
                && MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) == nil
            let volume = try resolveVolume(config: config, initialSelection: selection)
            if isFirstInstall {
                rollback = AdditionRollback(previous: nil, additions: Set(ids), resolved: volume.config, wasReady: false)
            }
            let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
            if let selection, let saved {
                let current = try Components.installedIDs(saved: saved)
                let additions = Set(ids).subtracting(current)
                let updated = saved.with(components: ids, profile: selection.profile).with(pinned: (saved.pinned ?? []) + selection.pinned)
                if updated != saved {
                    // Record the full set before changing any folder. Even an interrupted
                    // rollback must leave the agent able to find a busy image.
                    try MountLifecycleFiles.write(configuration: updated, config: config, fileManager: fileManager)
                    if !additions.isEmpty {
                        rollback = AdditionRollback(
                            previous: saved, additions: additions, resolved: volume.config,
                            wasReady: MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.state == .ready
                        )
                    }
                }
            }
            try writeLifecycleSnapshot(
                snapshot: MountLifecycleSnapshot(
                    state: .reconciling,
                    rootPath: volume.config.root,
                    volumeUUID: volume.uuid,
                    mountedIDs: []
                ),
                config: config
            )
            var reattached: [String] = []
            let folders = try prepareFolders(ids, config: volume.config, saved: saved, create: createImages, dryRun: false)
            var actions = volume.notes + folders.actions
            let mounts = Components.mounts(ids: ids, config: volume.config)
            actions.append(
                contentsOf: try reconcileUnlocked(
                    config: volume.config,
                    mounts: mounts,
                    dryRun: false,
                    createImages: createImages,
                    rollback: rollback,
                    onAttach: { reattached.append($0) },
                    onFailure: mountsWhatItCan ? { failures.append(($0, $1)) } : nil
                )
            )
            if !failures.isEmpty {
                let healthy = mounts.filter { mount in !failures.contains { $0.mount.id == mount.id } }
                for mount in healthy {
                    do { working += try verifiedMountedIDs(mounts: [mount]) } catch { failures.append((mount, error)) }
                }
                try lockEmptyBareMountFolders(config: volume.config)
                throw combined(failures)
            }
            let mountedIDs = try verifiedMountedIDs(mounts: mounts)
            var recovery = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.lastSleep
            if var report = recovery, report.recoveredAt == nil, report.volumeUUID == volume.uuid {
                let table = try state.mounts()
                for mount in mounts {
                    try PowerWindow.check()
                    guard let entry = table.entry(at: mount.mountPoint),
                          entry.fileSystem.lowercased() == "apfs", !entry.ownersIgnored,
                          !probe.isDead(mountPoint: mount.mountPoint) else {
                        throw CommandError("cannot verify APFS mount after wake for \(mount.id)", exitCode: 69)
                    }
                }
                report.wake = "ready, \(reattached.count) reattached, \(mountedIDs.count - reattached.count) existing verified"
                report.recoveredAt = Date()
                recovery = report
            }
            actions += try finish()
            if createImages {
                // The reserve is a convenience. It must never fail an install whose
                // images are already mounted.
                do {
                    actions.append(contentsOf: try reserve.ensure(config: volume.config, dryRun: false, fileManager: fileManager))
                } catch {
                    actions.append("skipped the free-space reserve: \(describe(error))")
                }
            }
            var ready = MountLifecycleSnapshot(state: .ready, rootPath: volume.config.root,
                                               volumeUUID: volume.uuid, mountedIDs: mountedIDs,
                                               lastError: folders.problems.isEmpty ? nil
                                                   : "The rest is ready. Run mounts repair for " + folders.problems.joined(separator: "; "))
            ready.lastSleep = recovery
            try writeLifecycleSnapshot(snapshot: ready, config: config)
            return actions
        } catch {
            try PowerWindow.check()
            var error = error
            var message = (error as? CommandError)?.message ?? error.localizedDescription
            if let rollback {
                let result = rollbackAdditions(rollback, config: config)
                message += result.message
                if result.settled {
                    throw CommandError(message, exitCode: (error as? CommandError)?.exitCode ?? 70)
                }
            }
            let state: MountLifecycleState
            // Another volume at this path says as clearly that the disk is gone: a program can make
            // the folder again, or a disk with the same name can take the place.
            let isWrongVolume = message.contains("UUID mismatch")
            // A disk that goes away can fail this question too. What is not proven dead stays.
            let isUnknown = message.contains("cannot determine external volume UUID")
            let isGone = message.hasPrefix(Self.rootUnavailable) && !message.hasPrefix(Self.lockedVolume)
            if isGone || isWrongVolume || isUnknown {
                // Images that are still attached are dead weight: an idle mount can stay listed,
                // accept writes that are lost, and block the next attach. Release the dead ones so
                // the locked folders show through.
                var problems: [String] = []
                var reasons: [String: String] = [:]
                do {
                    let effective = effectiveConfig(config)
                    _ = try releaseOrphanedAttachments(config: effective, dryRun: false) { reasons[$0] = $1 }
                    try lockEmptyBareMountFolders(config: effective)
                } catch {
                    problems.append(describe(error))
                }
                if let left = try? stillMounted(config: config), !left.isEmpty {
                    problems.append("still mounted: " + left.map { "\($0) (\(reasons[$0] ?? "macOS lists no image for it"))" }.joined(separator: ", "))
                }
                if !problems.isEmpty {
                    message = ([message] + problems).joined(separator: "; ")
                    error = CommandError(message, exitCode: (error as? CommandError)?.exitCode ?? 70)
                }
            }
            if message.hasPrefix(Self.rootUnavailable) {
                state = .waitingForVolume
            } else if isWrongVolume {
                state = .blockedWrongVolume
            } else if message.contains("different backend") {
                state = .blockedWrongBackend
            } else {
                state = .failed
            }
            if let hint = privacyHint(error, config: config) { message = hint + "\n" + message }
            var snapshot = MountLifecycleSnapshot(
                state: state,
                rootPath: config.root,
                volumeUUID: nil,
                mountedIDs: working,
                lastError: message
            )
            if !failures.isEmpty {
                snapshot.failures = Dictionary(failures.map { ($0.mount.id, describe($0.error)) }, uniquingKeysWith: { first, _ in first })
            }
            try? writeLifecycleSnapshot(snapshot: snapshot, config: config)
            if rollback != nil {
                throw CommandError(message, exitCode: (error as? CommandError)?.exitCode ?? 70)
            }
            throw error
        }
    }

    /// Folders on the disk that are not images. Install and repair create them and stop at a
    /// problem. Otherwise a missing folder is reported, and never keeps the images away.
    private func prepareFolders(
        _ ids: [String], config: StorageConfig, saved: MountConfiguration?, create: Bool, dryRun: Bool
    ) throws -> (actions: [String], problems: [String]) {
        func prepareInstallers() throws {
            guard !dryRun, ids.contains("runtime-installers") else { return }
            let folder = config.runtimeInstallers
            try StorageTransfer.checkPath(folder, below: config.root)
            if create { try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            guard fileManager.fileExists(atPath: folder) else {
                throw CommandError("missing runtime download folder at \(folder)", exitCode: 78)
            }
        }
        if create {
            try prepareInstallers()
            return (try ToolStorage.prepare(ids, config, saved, create: true, dryRun: dryRun), [])
        }
        var actions: [String] = []
        var problems: [String] = []
        for id in ids where id == "runtime-installers" || ToolStorage.all.contains(where: { $0.id == id }) {
            do {
                if id == "runtime-installers" {
                    try prepareInstallers()
                } else {
                    actions += try ToolStorage.prepare([id], config, saved, create: false, dryRun: dryRun)
                }
            } catch {
                try PowerWindow.check()
                problems.append("\(id): \(describe(error))")
            }
        }
        return (actions + problems.map { "Warning: " + $0 + ". Run mounts repair." }, problems)
    }

    static let lockedVolume = rootUnavailable + " (encrypted SSD locked)"
    static let rootUnavailable = "configured external root is not available"

    /// The configuration with the root where the volume is mounted right now. The volume is
    /// found by its UUID, so a volume that came back as "/Volumes/Name 1" is still found.
    /// Returns the given configuration when there is no saved identity, when the given root is
    /// not the saved one, or when the volume is absent. Checks nothing: see `resolvedConfig`.
    public func effectiveConfig(_ config: StorageConfig) -> StorageConfig {
        (try? currentLocation(config)) ?? config
    }

    /// Where to look for images to save. Without the saved list nobody can find the SSD by its UUID,
    /// and then the places from the last mounts count. Never for a change.
    public func savingConfig(_ config: StorageConfig) -> StorageConfig {
        let current = effectiveConfig(config)
        guard !fileManager.fileExists(atPath: current.root),
              (try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)) == nil,
              let known = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.knownRoots,
              let root = known.paths.last(where: { fileManager.fileExists(atPath: $0) }) else { return current }
        return withEarlierRoots(config.replacingRoot(root), volumeUUID: known.volumeUUID)
    }

    /// The configuration for scripts and the agent. While the volume is mounted as "Name 1" they
    /// keep the saved root: a temporary path would stop working at the next reconnect.
    func scriptConfig(_ config: StorageConfig) throws -> StorageConfig {
        guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
              !PathMatching.same(saved.rootPath, config.root),
              let root = try relocatedRoot(saved: saved), PathMatching.same(root, config.root) else {
            return config
        }
        return config.replacingRoot(saved.rootPath)
    }

    private func currentLocation(_ config: StorageConfig) throws -> StorageConfig {
        guard let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
              PathMatching.same(saved.rootPath, config.root),
              let root = try relocatedRoot(saved: saved),
              fileManager.fileExists(atPath: root) else {
            return config
        }
        return withEarlierRoots(config.replacingRoot(root), volumeUUID: saved.volumeUUID)
    }

    /// Only our own record for the same volume counts, and only while nothing else is at the old place.
    func withEarlierRoots(_ config: StorageConfig, volumeUUID: String) -> StorageConfig {
        guard let known = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.knownRoots,
              known.volumeUUID.caseInsensitiveCompare(volumeUUID) == .orderedSame else { return config }
        let earlier = known.paths.filter { !PathMatching.same($0, config.root) && isGone($0) }
        var config = config
        config.earlierRoots = earlier.isEmpty ? nil : earlier
        return config
    }

    /// Like `effectiveConfig`, but with every identity check of a reconcile: the root must be
    /// the saved one and must sit on the volume with the saved UUID. Without a saved identity
    /// the given configuration is returned as it is. Writes nothing.
    public func resolvedConfig(_ config: StorageConfig) throws -> StorageConfig {
        guard try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) != nil else {
            return config
        }
        return try resolveVolume(config: config, persistRelocation: false).config
    }

    /// Our folders that are in the mount table, dead or alive.
    func stillMounted(config: StorageConfig) throws -> [String] {
        let table = try state.mounts()
        return try ManagedMounts.installed(config: config, fileManager: fileManager).map(\.mountPoint)
            .filter { table.entry(at: $0) != nil }
    }

    /// After a round that did not find the disk, or found another one at its path.
    func deadFoldersRemain(config: StorageConfig) -> Bool {
        let state = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.state
        guard state == .waitingForVolume || state == .blockedWrongVolume else { return false }
        return (try? stillMounted(config: config).isEmpty) == false
    }

    /// Releases what an unplugged disk leaves behind, and nothing else.
    ///
    /// Only attachments whose image file is gone are looked at. That alone proves nothing (a
    /// volume renamed while mounted looks the same), so:
    /// - mounted on a managed folder: force-ejected only when the probe proves the mount dead;
    /// - one of this install's images, attached but not mounted: ejected without force;
    /// - anything else, including an image mounted somewhere unrelated: left alone.
    ///
    /// `onKept` gets each managed folder that is left alone, and why.
    public func releaseOrphanedAttachments(
        config: StorageConfig, dryRun: Bool, onKept: (String, String) -> Void = { _, _ in }
    ) throws -> [String] {
        var actions: [String] = []
        let managedMounts = try ManagedMounts.installed(config: config, fileManager: fileManager)
        for attachment in try state.attachments() {
            let managedMountPoints = attachment.mountPoints.filter { mountPoint in
                managedMounts.contains { PathMatching.same($0.mountPoint, mountPoint) }
            }
            func keep(_ reason: String) {
                for mount in managedMounts where managedMountPoints.contains(where: { PathMatching.same($0, mount.mountPoint) }) {
                    onKept(mount.mountPoint, reason)
                }
            }
            guard isGone(attachment.imagePath) else {
                keep("its image can still be reached")
                continue
            }
            if !managedMountPoints.isEmpty {
                guard managedMountPoints.count == attachment.mountPoints.count,
                      managedMountPoints.allSatisfy({ point in
                          managedMounts.contains { PathMatching.same($0.mountPoint, point)
                              && Self.isImage(attachment.imagePath, of: $0, root: config.root) }
                      }) else {
                    keep("another image is mounted there")
                    continue
                }
                if dryRun {
                    actions.append("release \(managedMountPoints.joined(separator: ", ")) if it no longer answers")
                    continue
                }
                if let alive = managedMountPoints.lazy.map({ probe.ask(mountPoint: $0) }).first(where: { !$0.isDead }) {
                    keep("it still answers: \(alive.text)")
                } else {
                    let dead = managedMounts.filter { mount in managedMountPoints.contains { PathMatching.same($0, mount.mountPoint) } }
                    markForCheck(dead, config: config)
                    for mount in dead {
                        try stopZombies(in: mount, attachment: attachment)
                    }
                    guard try state.attachments().contains(attachment) else {
                        keep("macOS changed its image meanwhile")
                        continue
                    }
                    let folders = managedMountPoints.joined(separator: ", ")
                    logger.notice("releasing the dead folder \(folders, privacy: .public)")
                    actions.append(contentsOf: try eject(attachment, force: true, dryRun: false))
                    logger.notice("released \(folders, privacy: .public)")
                    keep("macOS keeps it after the release")
                }
            } else if attachment.mountPoints.isEmpty,
                      managedMounts.contains(where: { Self.isImage(attachment.imagePath, of: $0, root: config.root) }) {
                // Not mounted, so nothing can be cut off. A failure here is not worth an error.
                if let released = try? eject(attachment, force: false, dryRun: dryRun) {
                    actions.append(contentsOf: released)
                }
            }
        }
        return actions
    }

    /// True for the configured image path, and for the same image seen through another mount
    /// path of the volume ("/Volumes/Name 1/..."): the path below the root is the same.
    private static func isImage(_ imagePath: String, of managedMount: ManagedMount, root: String) -> Bool {
        if PathMatching.same(imagePath, managedMount.imagePath) {
            return true
        }
        guard managedMount.imagePath.hasPrefix(root) else {
            return false
        }
        let suffix = String(managedMount.imagePath.dropFirst(root.count))
        return suffix.hasPrefix("/") && suffix.count > 1 && imagePath.hasSuffix(suffix)
    }

    /// "Gone" means the path does not exist. A path that cannot be examined (no permission, an
    /// unreachable share) is not gone.
    private func isGone(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) != 0 else {
            return false
        }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// A folder under a mount made by 0.3.3 is writable. Once its image is away, lock it like
    /// every other bare mount folder. A folder that holds data is left exactly as it is.
    private func lockEmptyBareMountFolders(config: StorageConfig) throws {
        let mounts = try state.mounts()
        for managedMount in try ManagedMounts.installed(config: config, fileManager: fileManager) {
            var isDirectory: ObjCBool = false
            guard mounts.entry(at: managedMount.mountPoint) == nil,
                  !isSymlink(managedMount.mountPoint),
                  fileManager.fileExists(atPath: managedMount.mountPoint, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  (try? fileManager.contentsOfDirectory(atPath: managedMount.mountPoint))?.isEmpty == true else {
                continue
            }
            try rejectSymlink(managedMount.mountPoint)
            try fileManager.setAttributes([.posixPermissions: Self.lockedMode], ofItemAtPath: managedMount.mountPoint)
        }
    }

    /// Removal can run offline. Accept only the configured root or its verified relocation.
    func uninstallConfig(_ given: StorageConfig, dryRun: Bool) throws -> StorageConfig {
        guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
            return given
        }
        let config: StorageConfig
        if PathMatching.same(saved.rootPath, given.root) {
            config = effectiveConfig(given)
        } else {
            guard let relocated = try relocatedRoot(saved: saved), PathMatching.same(relocated, given.root) else {
                throw CommandError("configured external root mismatch: expected \(saved.rootPath), found \(given.root)", exitCode: 78)
            }
            config = withEarlierRoots(given, volumeUUID: saved.volumeUUID)
        }
        if !dryRun, fileManager.fileExists(atPath: config.root) {
            let detected = try detectVolume(of: config.root)
            guard detected.uuid.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame else {
                throw CommandError("external volume UUID mismatch at \(config.root)", exitCode: 78)
            }
        }
        return config
    }

    /// Takes single components out of an install. The agent and the other components stay.
    /// The data stays in the image on the disk; the folder becomes an ordinary empty folder.
    public func uninstall(components request: ComponentRequest, config given: StorageConfig, dryRun: Bool) throws -> [String] {
        guard request.profile == nil else {
            throw CommandError("--profile does not apply to uninstall. Name components with --only or --except.", exitCode: 64)
        }
        let work: () throws -> [String] = {
            try MountOperation.requireClear(given)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
                throw try notInstalled(given)
            }
            let installed = try Components.installedIDs(saved: saved)
            // Checks the names. The profile is irrelevant here, so every tier may be named.
            let named = try Components.select(ComponentRequest(profile: .yolo, only: request.only ?? installed, except: request.except))
            let absent = named.filter { !installed.contains($0) }
            guard absent.isEmpty else {
                throw CommandError(
                    "not installed: \(absent.joined(separator: ", ")). Installed: \(installed.joined(separator: ", "))",
                    exitCode: 64
                )
            }
            guard named.count < installed.count else {
                throw CommandError(
                    "that is every installed component. To remove the whole install run mounts uninstall without --only.",
                    exitCode: 64
                )
            }

            try requireNoLegacyAgents(given)
            let config = try uninstallConfig(given, dryRun: dryRun)
            if !dryRun, named.contains("xcode-apps") { try XcodesSettings(config: config, runner: runner).requireRemovable() }
            var journal = try beginRemoval(config: config, ids: named, dryRun: dryRun)
            let mounts = Components.mounts(ids: named, config: config).detachOrder
            let result = unmount(mounts, dryRun: dryRun) { try journal?.record($0, config: config) }
            var actions = result.actions
            var firstFailure = result.first
            var removed = mounts.map(\.id).filter { result.failures[$0] == nil }
            for id in named where !mounts.contains(where: { $0.id == id }) {
                do {
                    try journal?.record(id, config: config)
                    removed.append(id)
                } catch { firstFailure = firstFailure ?? error }
            }
            let left = leftBehind(removed, config, saved)
            if !dryRun, !removed.isEmpty {
                let remaining = installed.filter { !removed.contains($0) }
                try MountLifecycleFiles.write(
                    configuration: saved.with(components: remaining, profile: nil).with(pinned: (saved.pinned ?? []) + removed)
                        .with(leftOnSSD: (saved.leftOnSSD ?? [:]).merging(left) { $1 }),
                    config: given,
                    fileManager: fileManager
                )
                if let previous = MountLifecycleFiles.loadSnapshot(config: given, fileManager: fileManager) {
                    let ids = Components.mounts(ids: remaining, config: config).map(\.id)
                    try writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(
                        state: previous.state, rootPath: previous.rootPath, volumeUUID: previous.volumeUUID,
                        mountedIDs: previous.mountedIDs.filter(ids.contains),
                        // A ready state only names missing folders, perhaps of what was just removed.
                        lastError: previous.state == .ready ? nil : previous.lastError
                    ), config: given)
                }
            }
            if let firstFailure {
                throw CommandError("\(describe(firstFailure))\nRun mounts recover to undo the interrupted uninstall.",
                                   exitCode: (firstFailure as? CommandError)?.exitCode ?? 74)
            }
            if removed.contains("xcode-apps") {
                actions += try XcodesSettings(config: config, runner: runner).remove(dryRun: dryRun)
            }
            try journal?.finish(config)
            let gone = removeCommands(removed, whole: false, config: given, dryRun: dryRun)
            return actions + gone.lines + switchedOffNotes(removed, left: left, config: config, saved: saved) + gone.advice
        }
        // Under the lock, so that the agent does not mount a folder again while it is removed.
        return try dryRun ? work() : MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
    }

    public func uninstall(
        config: StorageConfig,
        scope: LaunchdScope,
        unload: Bool,
        onReboot: Bool = false,
        dryRun: Bool
    ) throws -> [String] {
        if scope == .system || scope == .all {
            guard onReboot else {
                throw CommandError(
                    "system mounts must be retired with --on-reboot so active CoreSimulator runtime mounts are never detached",
                    exitCode: 78
                )
            }
            if !dryRun, geteuid() != 0 {
                throw CommandError("system mount retirement requires root", exitCode: 77)
            }
        }
        let work = {
            if scope != .system {
                try MountOperation.requireClear(config)
                if let missing = try missingSavedState(config) { throw missing.error }
            }
            if !dryRun, scope != .system, !unload, try agentIsLoaded(config: config) {
                throw CommandError("the mount agent is loaded. Run mounts uninstall --scope user --unload", exitCode: 78)
            }
            if !dryRun, scope != .system { try XcodesSettings(config: config, runner: runner).requireRemovable() }
            var journal = try scope == .system ? nil : beginRemoval(config: config, ids: nil, unload: unload, dryRun: dryRun)
            do {
                let uninstallAll = {
                    try uninstallLocked(config: config, scope: scope, unload: unload, dryRun: dryRun) { id in
                        try journal?.record(id, config: config)
                    }
                }
                var actions = try scope == .system ? uninstallAll() : retiringLegacyAgents(config, dryRun: dryRun, uninstallAll)
                try journal?.finish(config)
                // A dry run has no journal, and has left the saved list in place.
                let saved = dryRun && scope != .system ? try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) : nil
                if let ids = try journal?.ids ?? saved.map({ try Components.installedIDs(saved: $0) }) {
                    let gone = removeCommands(ids, whole: true, config: config, dryRun: dryRun)
                    actions += gone.lines + gone.advice
                }
                return actions
            } catch {
                guard journal != nil else { throw error }
                throw CommandError("\(describe(error))\nRun mounts recover with the same root and home to undo the interrupted uninstall.",
                                   exitCode: (error as? CommandError)?.exitCode ?? 74)
            }
        }
        return try dryRun || scope == .system ? work() : MountLifecycleFiles.withLock(config: config, fileManager: fileManager, operation: work)
    }

    /// The label is the same for every home. An agent that launchd loaded from the file of
    /// another home is not this one. Without a clear path it counts as this one.
    func agentIsLoaded(config: StorageConfig) throws -> Bool {
        try agentPrint(config: config) != nil
    }

    /// What launchd says about the agent of this home. Nil when it has not loaded it.
    func agentPrint(config: StorageConfig) throws -> String? {
        let target = agentTarget(config)
        let result = try runner.run("/bin/launchctl", arguments: ["print", target], environment: [:])
        if result.succeeded {
            let prefix = "path = "
            guard let loaded = result.stdout.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { $0.hasPrefix(prefix) })?.dropFirst(prefix.count), loaded.hasPrefix("/") else { return result.stdout }
            let (file, own) = (String(loaded) as NSString, config.mountUserLaunchAgentPath as NSString)
            // Compare the folders, because the file itself may be gone by now.
            let isOwn = file.lastPathComponent == own.lastPathComponent
                && PathMatching.same(file.deletingLastPathComponent, own.deletingLastPathComponent)
            return isOwn ? result.stdout : nil
        }
        if result.exitCode == 113 { return nil } // launchd could not find this service
        throw CommandError("cannot determine whether \(target) is loaded: \(result.stderr)", exitCode: 69)
    }

    /// Stop the agent of this home and wait until launchd has let go of it. A bootstrap or a
    /// check right after bootout would still find the old process.
    func stopAgent(config: StorageConfig) throws {
        guard try agentIsLoaded(config: config) else { return }
        let result = try runner.run("/bin/launchctl", arguments: ["bootout", agentTarget(config)], environment: [:])
        // 3 and 113: it left on its own in the meantime. 36: still in progress.
        guard result.succeeded || [3, 36, 113].contains(result.exitCode) else {
            throw CommandError("cannot stop the mount agent: \(result.stderr)", exitCode: 78)
        }
        // launchd kills a process that ignores the request after 20 seconds.
        let deadline = Date().addingTimeInterval(25)
        while try agentIsLoaded(config: config) {
            guard Date() < deadline else { throw CommandError("mount agent is still loaded", exitCode: 78) }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func startAgent(config: StorageConfig) throws {
        try stopAgent(config: config)
        do {
            try runOrThrow(["/bin/launchctl", "bootstrap", "gui/\(getuid())", config.mountUserLaunchAgentPath])
        } catch {
            guard agentIsTurnedOff(config) else { throw error }
            throw CommandError("The mount agent is turned off. \(Self.turnedOff)\n\(describe(error))", exitCode: 78)
        }
    }

    private func agentTarget(_ config: StorageConfig) -> String {
        "gui/\(getuid())/\(config.mountUserLaunchAgentLabel)"
    }

    static let lostAgentFile = "The previous agent file was already missing, so that agent cannot start again. Run mounts repair --load."

    /// Run the restored agent file. Always stop first: an agent that launchd still lists may be
    /// about to exit.
    func restartPreviousAgent(config: StorageConfig) -> [String] {
        do {
            try startAgent(config: config)
            return ["Restarted the previous agent."]
        } catch {
            return ["Could not restart the previous agent: \(describe(error)). Run mounts repair --load."]
        }
    }

    /// Never recursively remove a directory in place of a lifecycle file.
    func unlinkRecord(_ path: String) throws {
        if unlink(path) != 0, errno != ENOENT {
            throw CommandError("cannot remove \(path): \(String(cString: strerror(errno)))", exitCode: 74)
        }
    }

    func uninstallLocked(
        config given: StorageConfig, scope: LaunchdScope, unload: Bool, dryRun: Bool,
        alreadyDetached: Bool = false, didDetach: @escaping (String) throws -> Void = { _ in }
    ) throws -> [String] {
        let config = try scope == .system ? given : uninstallConfig(given, dryRun: dryRun)
        var actions: [String] = []
        if scope == .user || scope == .all {
            try StorageTransfer.checkPath(config.home + "/Library/LaunchAgents", below: config.home)
            let loaded = try !dryRun && agentIsLoaded(config: config)
            if loaded && !unload {
                throw CommandError("the mount agent is loaded. Run mounts uninstall --scope user --unload", exitCode: 78)
            }
            if !alreadyDetached {
                // Attempts every mount, but keeps the agent and records if any stays.
                var mounts = try ManagedMounts.installed(config: config, fileManager: fileManager)
                if try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) == nil {
                    // MissingSavedState found nothing of this home, so what is attached is of another one.
                    let attached = try state.attachments()
                    mounts.removeAll { !attached.attachments(of: $0, probe: probe).isEmpty }
                }
                let result = unmount(mounts, dryRun: dryRun, closed: didDetach)
                if let failure = result.first { throw failure }
                actions += result.actions
            }
            if unload {
                actions.append("launchctl bootout \(agentTarget(config))")
                if !dryRun { try stopAgent(config: config) }
            }
            if !dryRun, try agentIsLoaded(config: config) {
                throw CommandError("mount agent is still loaded. Keeping the configuration.", exitCode: 78)
            }
            actions += try XcodesSettings(config: config, runner: runner).remove(dryRun: dryRun)
            actions.append("rm -f \(config.mountUserLaunchAgentPath.shellQuoted)")
            if !dryRun {
                try unlinkRecord(config.mountUserLaunchAgentPath)
            }
        }

        if scope == .system || scope == .all {
            if unload {
                actions.append("launchctl bootout system \(config.mountSystemLaunchDaemonPath.shellQuoted) || true")
                actions.append("launchctl bootout system \(config.systemLaunchDaemonPath.shellQuoted) || true")
                if !dryRun {
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "system", config.mountSystemLaunchDaemonPath], environment: [:])
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "system", config.systemLaunchDaemonPath], environment: [:])
                }
            }
            actions.append("rm -f \(config.mountSystemLaunchDaemonPath.shellQuoted)")
            actions.append("rm -f \(config.mountSystemHelperPath.shellQuoted)")
            actions.append("rm -f \(config.systemLaunchDaemonPath.shellQuoted)")
            actions.append("rm -f \(config.cacheHelperPath.shellQuoted)")
            actions.append("restart required to release retired system sparsebundles safely")
            if !dryRun {
                try unlinkRecord(config.mountSystemLaunchDaemonPath)
                try unlinkRecord(config.mountSystemHelperPath)
                try unlinkRecord(config.systemLaunchDaemonPath)
                try unlinkRecord(config.cacheHelperPath)
            }
        }

        if scope == .user || scope == .all {
            // Nothing is installed any more. Without this a later install would be treated
            // as a change of the old one, and status would keep reporting an old state.
            for path in [config.mountStatePath, config.mountConfigurationPath, AgentRecord.path(config), DoctorRecord.path(config)] + LegacyInstall.records(config) where fileManager.fileExists(atPath: path) {
                actions.append("rm -f \(path.shellQuoted)")
                if !dryRun {
                    try unlinkRecord(path)
                }
            }
        }

        return actions
    }

    public func status(config: StorageConfig, scope: LaunchdScope, detailed: Bool = false) -> MountStatusReport {
        do {
            try MountOperation.requireClear(config)
            let statuses = try componentStatuses(config: config)
            // Images that cannot be listed have a check of their own.
            if let missing = try? missingSavedState(config) {
                return MountStatusReport(checks: [missing.check] + localChecks(config: config),
                                         lifecycle: MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager), components: statuses)
            }
            var unavailable: [String] = []
            var lifecycle = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)
            let current: StorageConfig
            do {
                current = try resolvedConfig(config)
            } catch let error as CommandError {
                let state: MountLifecycleState = error.message.hasPrefix(Self.rootUnavailable) ? .waitingForVolume
                    : (error.message.contains("UUID mismatch") ? .blockedWrongVolume : .failed)
                var waiting = MountLifecycleSnapshot(state: state, rootPath: config.root,
                    volumeUUID: lifecycle?.volumeUUID, mountedIDs: [], lastError: error.message)
                waiting.lastSleep = lifecycle?.lastSleep
                let identity = offlineCheck(error, config: config) ?? DoctorCheck(.fail, "External SSD identity", detail: error.message)
                return MountStatusReport(checks: [identity] + localChecks(config: config),
                                         lifecycle: waiting, components: statuses)
            }
            let checks = mountChecks(config: current, scope: scope, includeLaunchd: true, unavailable: &unavailable)
            if let saved = lifecycle, saved.state == .ready, !unavailable.isEmpty {
                // Report current evidence without racing the agent's on-disk snapshot.
                lifecycle = MountLifecycleSnapshot(state: .failed, rootPath: saved.rootPath, volumeUUID: saved.volumeUUID,
                    mountedIDs: saved.mountedIDs.filter { !unavailable.contains($0) },
                    lastError: "Check the disk and run mounts repair for " + unavailable.joined(separator: ", "))
                lifecycle?.lastSleep = saved.lastSleep
            }
            var report = MountStatusReport(checks: checks, lifecycle: lifecycle, components: statuses)
            report.space = space(config: current, unavailable: unavailable)
            if detailed { report.usage = ssdUsage(config: current, unavailable: unavailable) }
            return report
        } catch {
            return MountStatusReport(checks: [DoctorCheck(.fail, "Saved configuration is usable", detail: describe(error))])
        }
    }

    /// Every component of this version, with whether this install has it.
    public func componentStatuses(config: StorageConfig) throws -> [ComponentStatus] {
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
        let installed = try saved.map { try Components.installedIDs(saved: $0) } ?? []
        let current = saved.map { config.replacingRoot($0.rootPath) } ?? config
        let root = fileManager.fileExists(atPath: current.root) ? current.root : nil
        return Components.all.map { component in
            let mounts = component.mounts(config: config)
            let reason = installed.contains(component.id) ? nil : leftOut(component.id, current, saved)
            return ComponentStatus(
                id: component.id,
                title: component.title,
                tier: component.tier,
                installed: installed.contains(component.id),
                whenUnplugged: component.whenUnplugged,
                mountPoints: mounts.map(\.mountPoint),
                minimumMacOS: component.minimumMacOS,
                supported: component.minimumMacOS <= ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                data: component.data,
                testedMacOS: component.testedMacOS,
                pinned: saved?.pinned?.contains(component.id) == true,
                note: reason.map { Components.note(component.id, $0, root: root) } ?? Components.note(component.id),
                isLeftOut: reason != nil
            )
        }
    }

    public func mountChecks(config: StorageConfig, scope: LaunchdScope, includeLaunchd: Bool) -> [DoctorCheck] {
        var unavailable: [String] = []
        return mountChecks(config: config, scope: scope, includeLaunchd: includeLaunchd, unavailable: &unavailable)
    }

    func mountChecks(
        config: StorageConfig, scope: LaunchdScope, includeLaunchd: Bool, unavailable: inout [String]
    ) -> [DoctorCheck] {
        var checks: [DoctorCheck] = []
        let mounts: [ManagedMount]
        do {
            mounts = try ManagedMounts.matching(scope: scope, config: config, fileManager: fileManager)
        } catch {
            return [DoctorCheck(.fail, "Saved configuration is usable", detail: describe(error))]
        }

        // "Cannot tell" is reported as its own failure. It is never shown as "not mounted".
        var mountEntries: [MountEntry]?
        var attachments: [DiskImageAttachment]?
        do {
            mountEntries = try state.mounts()
        } catch {
            checks.append(DoctorCheck(.fail, "Mount table is readable", detail: describe(error)))
        }
        do {
            attachments = try state.attachments()
        } catch {
            checks.append(DoctorCheck(.fail, "Attached disk images are listable", detail: describe(error)))
        }

        if let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
           saved.components?.contains("runtime-installers") == true, scope != .system {
            let label = "Runtime installer directory exists"
            do {
                try StorageTransfer.checkPath(config.runtimeInstallers, below: config.root)
                guard let folder = try StorageTransfer.info(config.runtimeInstallers),
                      let root = try StorageTransfer.info(config.root), folder.st_dev == root.st_dev else {
                    throw CommandError("expected installer directory on the configured volume: \(config.runtimeInstallers)")
                }
                checks.append(DoctorCheck(.pass, label, detail: config.runtimeInstallers))
            } catch {
                unavailable.append("runtime-installers")
                checks.append(DoctorCheck(.fail, label, detail: describe(error)))
            }
        }
        if scope != .system {
            let tools = toolChecks(config)
            checks += tools
            unavailable += tools.filter { $0.status == .fail }.map { String($0.label.prefix { $0 != " " }) }
        }
        for managedMount in mounts {
            checks.append(symlinkCheck(managedMount))
            for (path, backup) in leftovers(of: managedMount, config: config) {
                let size = "(\(DiskUsage.text(DiskUsage.bytes(path))))"
                checks.append(DoctorCheck(.warn, "Old local copy of \(managedMount.id) still uses space on this Mac", detail: backup == nil
                    ? "\(path) \(size) has no backup on the SSD. Inspect it, then delete it yourself."
                    : "\(path) \(size). Run mounts repair to remove it."))
            }
            do {
                try validateMountPaths(managedMount)
            } catch {
                unavailable.append(managedMount.id)
                checks.append(DoctorCheck(.fail, "Mount \(managedMount.id) storage path", detail: describe(error)))
                // Report a mismatched backend from the inventory without probing the unsafe path.
                if let attachments, !attachments.show(managedMount, probe: probe) {
                    checks.append(DoctorCheck(.fail, "Mount \(managedMount.id) uses configured sparsebundle", detail: managedMount.imagePath))
                }
                continue
            }
            let image = imageCheck(managedMount)
            checks.append(image)
            if image.status == .fail { unavailable.append(managedMount.id) }
            if managedMount.readOnlyRuntime {
                do { _ = try verifiedMountedIDs(mounts: [managedMount]) }
                catch {
                    unavailable.append(managedMount.id)
                    checks.append(DoctorCheck(.fail, "Read-only runtime image", detail: describe(error)))
                }
            }
            guard let mountEntries, let attachments else {
                unavailable.append(managedMount.id)
                continue
            }
            checks.append(mountCheck(managedMount, mounts: mountEntries))
            // After a quick replug both tables can agree while the old mount still returns ENXIO.
            if mountEntries.entry(at: managedMount.mountPoint) == nil ||
                !attachments.show(managedMount, probe: probe) ||
                isSymlink(managedMount.mountPoint) {
                unavailable.append(managedMount.id)
            } else if probe.isDead(mountPoint: managedMount.mountPoint) {
                unavailable.append(managedMount.id)
                checks.append(DoctorCheck(.fail, "Mount \(managedMount.id) has a stale attachment", detail: managedMount.mountPoint))
                continue
            }
            checks.append(apfsCheck(managedMount, mounts: mountEntries))
            checks.append(ownersCheck(managedMount, mounts: mountEntries))
            checks.append(backendCheck(managedMount, attachments: attachments))
        }

        if scope == .user || scope == .all, !mounts.isEmpty {
            checks.append(reserve.check(config: config, fileManager: fileManager))
        }

        if includeLaunchd {
            if scope == .user || scope == .all {
                checks += localChecks(config: config)
            }
            if scope == .system || scope == .all {
                checks.append(contentsOf: legacySystemChecks(config: config, attachments: attachments ?? []))
            }
        }

        return checks
    }

    private func legacySystemChecks(config: StorageConfig, attachments: [DiskImageAttachment]) -> [DoctorCheck] {
        var checks = [
            pathAbsent(config.mountSystemLaunchDaemonPath, label: "Legacy mount system LaunchDaemon is absent"),
            pathAbsent(config.mountSystemHelperPath, label: "Legacy mount system helper is absent"),
            pathAbsent(config.systemLaunchDaemonPath, label: "Legacy cache LaunchDaemon is absent"),
            pathAbsent(config.cacheHelperPath, label: "Legacy cache helper is absent")
        ]
        for managedMount in ManagedMounts.legacySystem(config: config) {
            let attached = attachments.contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint)
            checks.append(
                attached
                    ? DoctorCheck(
                        .fail,
                        "Legacy system mount \(managedMount.id) is detached",
                        detail: "restart after retiring the system LaunchDaemons"
                    )
                    : DoctorCheck(.pass, "Legacy system mount \(managedMount.id) is detached")
            )
        }
        return checks
    }

    private func legacySystemIsActive(config: StorageConfig) throws -> Bool {
        let paths = [
            config.mountSystemLaunchDaemonPath,
            config.mountSystemHelperPath,
            config.systemLaunchDaemonPath,
            config.cacheHelperPath
        ]
        if paths.contains(where: fileManager.fileExists(atPath:)) {
            return true
        }
        let attachments = try state.attachments()
        return ManagedMounts.legacySystem(config: config).contains { managedMount in
            attachments.contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint)
        }
    }

    private func pathAbsent(_ path: String, label: String) -> DoctorCheck {
        fileManager.fileExists(atPath: path)
            ? DoctorCheck(.fail, label, detail: path)
            : DoctorCheck(.pass, label, detail: path)
    }

    private func createSparsebundles(mounts: [ManagedMount], dryRun: Bool) throws -> [String] {
        var actions: [String] = []
        for managedMount in mounts where !managedMount.readOnlyRuntime {
            let parent = URL(fileURLWithPath: managedMount.imagePath).deletingLastPathComponent().path
            actions.append("mkdir -p \(parent.shellQuoted)")
            if !dryRun {
                try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
            }
            if !fileManager.fileExists(atPath: managedMount.imagePath) {
                actions.append(
                    contentsOf: images.createPlan(
                        imagePath: managedMount.imagePath,
                        size: managedMount.defaultSize,
                        volumeName: managedMount.volumeName
                    )
                )
                if !dryRun {
                    // A stop halfway leaves an image without a file system. Under its own name
                    // every later repair would take it for a good one.
                    let partial = parent + "/" + managedMount.id + ".partial.sparsebundle"
                    if try StorageTransfer.info(partial) != nil {
                        for attachment in try state.attachments().attachments(of: partial) {
                            _ = try eject(attachment, force: false, dryRun: false)
                        }
                        try StorageTransfer.removeTree(partial, using: fileManager)
                    }
                    try images.create(
                        imagePath: partial,
                        size: managedMount.defaultSize,
                        volumeName: managedMount.volumeName,
                        fileManager: fileManager
                    )
                    if fileManager.fileExists(atPath: partial) {
                        try StorageTransfer.renameExclusive(partial, managedMount.imagePath)
                    }
                    if Components.component(managedMount.id)?.data == .rebuildable {
                        do { try StorageTransfer.excludeFromBackup(managedMount.imagePath) }
                        catch { actions.append("Warning: could not leave \(managedMount.imagePath) out of backups") }
                    }
                }
            }
        }
        return actions
    }

    private func reconcileUnlocked(
        config: StorageConfig,
        mounts: [ManagedMount],
        dryRun: Bool,
        createImages: Bool,
        rollback: AdditionRollback? = nil,
        onAttach: (String) -> Void = { _ in },
        onFailure: ((ManagedMount, Error) -> Void)? = nil
    ) throws -> [String] {
        var actions: [String] = []
        if let onFailure {
            for mount in mounts {
                do {
                    try Components.refuseLink(at: mount.mountPoint, below: config.home)
                    try validateMountPaths(mount)
                    try requireImage(mount)
                    try requireNoKnownDamage(mount, config: config)
                    actions += try self.mount(managedMount: mount, config: config, dryRun: dryRun, rollback: nil, onAttach: onAttach)
                } catch {
                    try PowerWindow.check()
                    onFailure(mount, error)
                }
            }
            return actions
        }
        for mount in mounts {
            try Components.refuseLink(at: mount.mountPoint, below: config.home)
            try validateMountPaths(mount)
        }
        if createImages {
            actions.append(contentsOf: try createSparsebundles(mounts: mounts, dryRun: dryRun))
        } else {
            for managedMount in mounts { try requireImage(managedMount) }
        }
        for managedMount in mounts {
            try PowerWindow.check()
            actions += try mount(
                managedMount: managedMount,
                config: config,
                dryRun: dryRun,
                rollback: rollback,
                onAttach: onAttach
            )
        }
        return actions
    }

    private func requireImage(_ mount: ManagedMount) throws {
        guard fileManager.fileExists(atPath: mount.imagePath) else {
            throw CommandError("missing sparsebundle: \(mount.imagePath)", exitCode: 78)
        }
    }

    /// One failure keeps its words. Only when every one needs the user, trying again is no use.
    private func combined(_ failures: [(mount: ManagedMount, error: Error)]) -> Error {
        guard failures.count > 1 else { return failures[0].error }
        let codes = failures.map { ($0.error as? CommandError)?.exitCode ?? 70 }
        return CommandError(failures.map { "\($0.mount.id): \(describe($0.error))" }.joined(separator: "\n"),
                            exitCode: codes.first { $0 != 78 } ?? 78)
    }

    private struct ResolvedVolume {
        let uuid: String
        let config: StorageConfig
        let notes: [String]
    }

    struct DetectedVolume {
        let uuid: String
        let relativePath: String?
    }

    /// Checks that the root is on the volume this install belongs to, and finds that volume by
    /// UUID when it is mounted somewhere else than last time.
    private func resolveVolume(config: StorageConfig, initialSelection: Selection? = nil, persistRelocation: Bool = true) throws -> ResolvedVolume {
        guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) else {
            guard fileManager.fileExists(atPath: config.root) else {
                throw CommandError("\(Self.rootUnavailable): \(config.root)", exitCode: 69)
            }
            let detected = try detectVolume(of: config.root)
            try MountLifecycleFiles.write(
                configuration: MountConfiguration(
                    rootPath: config.root,
                    volumeUUID: detected.uuid,
                    volumeRelativePath: detected.relativePath,
                    components: initialSelection?.ids,
                    profile: initialSelection?.profile
                ).with(pinned: initialSelection?.pinned ?? []),
                config: config,
                fileManager: fileManager
            )
            return ResolvedVolume(uuid: detected.uuid, config: config, notes: [])
        }

        if let root = try relocatedRoot(saved: saved),
           fileManager.fileExists(atPath: root) || !fileManager.fileExists(atPath: config.root) {
            guard PathMatching.same(config.root, saved.rootPath) || PathMatching.same(config.root, root) else {
                throw CommandError(
                    "configured external root mismatch: expected \(saved.rootPath), found \(config.root)",
                    exitCode: 78
                )
            }
            guard fileManager.fileExists(atPath: root) else {
                throw CommandError("\(Self.rootUnavailable): \(root)", exitCode: 69)
            }
            // The path came from a lookup by UUID. Prove that it really is on that volume: a
            // symbolic link or another volume mounted below it must not be accepted.
            let detected = try detectVolume(of: root)
            guard detected.uuid.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame else {
                throw CommandError(
                    "external volume UUID mismatch at \(root): expected \(saved.volumeUUID), found \(detected.uuid)",
                    exitCode: 78
                )
            }
            // The saved root stays what the user configured (the agent keeps being started
            // with it). Where the volume is today is worked out again on every run.
            let notes = PathMatching.same(root, saved.rootPath)
                ? []
                : ["volume \(saved.volumeUUID) is mounted somewhere else: using \(root.shellQuoted) for \(saved.rootPath.shellQuoted)"]
            return ResolvedVolume(uuid: saved.volumeUUID, config: withEarlierRoots(config.replacingRoot(root), volumeUUID: saved.volumeUUID), notes: notes)
        }

        guard fileManager.fileExists(atPath: config.root) else {
            throw CommandError("\(Self.rootUnavailable): \(config.root)", exitCode: 69)
        }
        guard PathMatching.same(saved.rootPath, config.root) else {
            throw CommandError(
                "configured external root mismatch: expected \(saved.rootPath), found \(config.root)",
                exitCode: 78
            )
        }
        let detected = try detectVolume(of: config.root)
        // No answer from diskutil, for example on a busy Mac, does not say that this is another disk.
        guard saved.volumeUUID.hasPrefix("local:") || !detected.uuid.hasPrefix("local:") else {
            throw CommandError("cannot determine external volume UUID for \(config.root)", exitCode: 69)
        }
        guard detected.uuid == saved.volumeUUID else {
            throw CommandError(
                "external volume UUID mismatch at \(config.root): expected \(saved.volumeUUID), found \(detected.uuid). "
                    + "The expected volume is not attached, and this folder is on another volume.",
                exitCode: 78
            )
        }
        if persistRelocation, saved.volumeRelativePath == nil, let relativePath = detected.relativePath {
            // Written by 0.3.3 or earlier: add what is needed to find the volume by UUID later.
            try MountLifecycleFiles.write(
                configuration: saved.with(volumeRelativePath: relativePath),
                config: config,
                fileManager: fileManager
            )
        }
        return ResolvedVolume(uuid: detected.uuid, config: config, notes: [])
    }

    /// Where the saved root is right now, when its volume can be found by UUID. Nil when the
    /// identity cannot be used for a lookup or the volume is not mounted.
    func relocatedRoot(saved: MountConfiguration) throws -> String? {
        guard !saved.volumeUUID.hasPrefix("local:"),
              let relative = saved.volumeRelativePath ?? Self.relativePath(belowVolumes: saved.rootPath) else {
            return nil
        }
        // A copy of the disk has the same UUID, and the lookup below can name it instead.
        if fileManager.fileExists(atPath: saved.rootPath), let here = try? detectVolume(of: saved.rootPath), here.relativePath == relative,
           here.uuid.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame { return saved.rootPath }
        guard let volume = try VolumeInfo.read(saved.volumeUUID, runner: runner),
              volume.VolumeUUID?.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame else {
            return nil
        }
        if volume.Locked == true {
            throw CommandError("\(Self.lockedVolume): unlock the encrypted SSD in Finder or Disk Utility", exitCode: 69)
        }
        guard let mountPoint = volume.MountPoint, mountPoint.hasPrefix("/") else {
            return nil
        }
        return relative.isEmpty ? mountPoint : "\(mountPoint)/\(relative)"
    }

    /// "/Volumes/Name/a/b" gives "a/b". Used for files that 0.3.3 wrote without a relative path.
    static func relativePath(belowVolumes rootPath: String) -> String? {
        let components = URL(fileURLWithPath: rootPath).standardizedFileURL.pathComponents
        guard components.count >= 3, components[0] == "/", components[1] == "Volumes" else {
            return nil
        }
        return components.dropFirst(3).joined(separator: "/")
    }

    /// The volume that holds `path`: its UUID, and where `path` sits inside it.
    /// `diskutil info` only accepts disks and mount points, so the device is looked up first.
    func detectVolume(of path: String) throws -> DetectedVolume {
        var info = statfs()
        guard statfs(path, &info) == 0 else {
            throw CommandError(
                "cannot determine external volume UUID for \(path): \(String(cString: strerror(errno)))",
                exitCode: 69
            )
        }
        let device = withUnsafePointer(to: &info.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let mountPoint = withUnsafePointer(to: &info.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }

        let detectedUUID = try VolumeInfo.read(device, runner: runner)?.VolumeUUID
        guard let uuid = detectedUUID ?? (path.hasPrefix("/Volumes/") ? nil : "local:\(path)"), !uuid.isEmpty else {
            throw CommandError("cannot determine external volume UUID for \(path) (device \(device))", exitCode: 69)
        }

        // realpath, not URL.resolvingSymlinksInPath: that one drops "/private", and the mount
        // point reported by the kernel keeps it.
        let resolvedPath = realpath(path, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? path
        let relativePath: String?
        if resolvedPath == mountPoint {
            relativePath = ""
        } else if mountPoint != "/", resolvedPath.hasPrefix("\(mountPoint)/") {
            relativePath = String(resolvedPath.dropFirst(mountPoint.count + 1))
        } else {
            relativePath = nil
        }
        return DetectedVolume(uuid: uuid, relativePath: detectedUUID == nil ? nil : relativePath)
    }

    func verifiedMountedIDs(mounts managedMounts: [ManagedMount]) throws -> [String] {
        let mounts = try state.mounts()
        let attachments = try state.attachments()

        var mountedIDs: [String] = []
        for managedMount in managedMounts {
            guard mounts.entry(at: managedMount.mountPoint) != nil else {
                throw CommandError("mount did not appear after reconciliation: \(managedMount.mountPoint)", exitCode: 69)
            }
            guard attachments.show(managedMount, probe: probe) else {
                throw CommandError(
                    "mountpoint is mounted from a different backend: \(managedMount.mountPoint)",
                    exitCode: 78
                )
            }
            if managedMount.readOnlyRuntime {
                var info = statfs()
                guard statfs(managedMount.mountPoint, &info) == 0, info.f_flags & UInt32(MNT_RDONLY) != 0 else {
                    throw CommandError("expected a read-only runtime mount", exitCode: 78)
                }
                let profiles = managedMount.mountPoint + "/Library/Developer/CoreSimulator/Profiles/Runtimes"
                try StorageTransfer.checkPath(profiles, below: managedMount.mountPoint)
                guard try StorageTransfer.entries(profiles).contains(where: { $0.hasSuffix(".simruntime") }) else {
                    throw CommandError("expected an Apple runtime image containing Profiles/Runtimes", exitCode: 78)
                }
            }
            mountedIDs.append(managedMount.id)
        }
        return mountedIDs
    }

    func writeLifecycleSnapshot(
        snapshot: MountLifecycleSnapshot,
        config: StorageConfig
    ) throws {
        try PowerWindow.check()
        var snapshot = snapshot
        let previous = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)
        if snapshot.lastSleep == nil, var report = previous?.lastSleep,
           snapshot.volumeUUID == nil || snapshot.volumeUUID == report.volumeUUID {
            if snapshot.state != .sleeping && report.recoveredAt == nil {
                report.wake = snapshot.state == .ready
                    ? "ready, verified " + snapshot.mountedIDs.joined(separator: ", ")
                    : snapshot.state.rawValue
            }
            snapshot.lastSleep = report
        }
        // Disk Arbitration can report disappearance before the sleep callback.
        // Carry confirmation only while waiting for the same missing volume.
        if snapshot.state == .waitingForVolume, snapshot.volumeUUID == nil,
           let previous, previous.state == .waitingForVolume, let verified = previous.verifiedEjectionAt,
           let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
           previous.volumeUUID == saved.volumeUUID {
            let history = snapshot.lastSleep
            snapshot = MountLifecycleSnapshot(state: .waitingForVolume, rootPath: previous.rootPath,
                volumeUUID: saved.volumeUUID, mountedIDs: [], lastError: snapshot.lastError)
            snapshot.verifiedEjectionAt = verified
            snapshot.lastSleep = history
        }
        snapshot.attachedRoots = attachedRoots(for: snapshot, previous: previous?.knownRoots)
        snapshot.unchecked = previous?.unchecked
        snapshot.runtimesUnseen = previous?.runtimesUnseen
        // The next connection of the disk asks again.
        snapshot.damaged = snapshot.state == .waitingForVolume ? nil : previous?.damaged
        snapshot.unanswered = snapshot.state == .waitingForVolume ? nil : previous?.unanswered
        if let previous, previous.damaged == snapshot.damaged, previous.unanswered == snapshot.unanswered, previous.lastSleep == snapshot.lastSleep,
           previous.verifiedEjectionAt == snapshot.verifiedEjectionAt, previous.failures == snapshot.failures,
           previous.state == snapshot.state,
           previous.rootPath == snapshot.rootPath,
           previous.volumeUUID == snapshot.volumeUUID,
           previous.mountedIDs == snapshot.mountedIDs,
           previous.lastError == snapshot.lastError,
           previous.attachedRoots == snapshot.attachedRoots {
            return
        }
        try MountLifecycleFiles.write(
            snapshot: snapshot,
            config: config,
            fileManager: fileManager
        )
    }

    /// Written before the images are attached, so a later rename cannot come first.
    private func attachedRoots(for snapshot: MountLifecycleSnapshot, previous: AttachedRoots?) -> AttachedRoots? {
        guard let uuid = snapshot.volumeUUID, [.reconciling, .ready].contains(snapshot.state) else { return previous }
        var paths = previous?.volumeUUID == uuid ? previous?.paths ?? [] : []
        paths.removeAll { PathMatching.same($0, snapshot.rootPath) }
        if !paths.isEmpty, let attached = try? state.attachments() {
            paths.removeAll { attached.attachments(under: $0).isEmpty }
        }
        return AttachedRoots(volumeUUID: uuid, paths: paths + [snapshot.rootPath])
    }

    // Mounts may be reconciled long after installation. Recheck both sides even
    // when the image already exists, including intermediate directories.
    private func validateMountPaths(_ mount: ManagedMount) throws {
        try rejectSymlink(mount.mountPoint)
        let root = root(of: mount)
        let path = mount.readOnlyRuntime ? (mount.imagePath as NSString).deletingLastPathComponent : mount.imagePath
        try StorageTransfer.checkPath(path, below: root)
        if mount.readOnlyRuntime {
            guard let image = try StorageTransfer.info(mount.imagePath), image.st_mode & S_IFMT == S_IFREG else {
                throw CommandError("missing or linked runtime image: \(mount.imagePath)", exitCode: 78)
            }
        }
        if let base = try StorageTransfer.info(root) {
            guard base.st_mode & S_IFMT == S_IFDIR,
                  try StorageTransfer.info(path).map({ $0.st_dev == base.st_dev }) ?? true else {
                throw CommandError("image path is outside the configured volume: \(path)", exitCode: 78)
            }
        }
    }

    func mount(
        managedMount: ManagedMount,
        config: StorageConfig,
        dryRun: Bool,
        rollback: AdditionRollback?,
        onAttach: (String) -> Void = { _ in }
    ) throws -> [String] {
        try validateMountPaths(managedMount)

        let mounts = try state.mounts()
        let attachments = try state.attachments()

        var actions: [String] = []
        if mounts.entry(at: managedMount.mountPoint) != nil {
            let occupants = attachments.filter { attachment in
                attachment.mountPoints.contains { PathMatching.same($0, managedMount.mountPoint) }
            }
            let isConfiguredImage = attachments.show(managedMount, probe: probe)
            // Force is only for a mount that is proven dead: what a pulled disk leaves behind.
            // A dry run changes nothing, so it does not probe either.
            let isDead = !dryRun
                && !occupants.isEmpty
                && occupants.allSatisfy { occupant in
                    occupant.mountPoints.allSatisfy { PathMatching.same($0, managedMount.mountPoint) }
                        && (PathMatching.same(occupant.imagePath, managedMount.imagePath)
                            || (isGone(occupant.imagePath) && Self.isImage(occupant.imagePath, of: managedMount, root: root(of: managedMount))))
                }
                && probe.isDead(mountPoint: managedMount.mountPoint)
            if !isDead {
                if isConfiguredImage {
                    if !dryRun { markInUse(managedMount, config: config) }
                    return ["already mounted \(managedMount.mountPoint.shellQuoted)"]
                }
                // Alive, or not ours: never eject it.
                let looksRenamed = occupants.contains { occupant in
                    isGone(occupant.imagePath) && Self.isImage(occupant.imagePath, of: managedMount, root: root(of: managedMount))
                }
                throw CommandError(
                    "mountpoint is already mounted from a different backend: \(managedMount.mountPoint)"
                        + (looksRenamed
                            ? "\nIts image file is no longer at \(occupants.map(\.imagePath).joined(separator: ", ")). "
                                + "If the external volume was renamed or moved while mounted, eject it and connect it again."
                            : ""),
                    exitCode: 78
                )
            }
            actions += try cutOff(occupants, of: managedMount, config: config)
        }

        let nestedMounts = mounts.nested(under: managedMount.mountPoint).map(\.mountPoint)
        guard nestedMounts.isEmpty else {
            throw CommandError(
                """
                mountpoint contains active nested mounts: \(nestedMounts.joined(separator: ", "))
                Shut down simulators and detach those mounts before mounting \(managedMount.mountPoint).
                """,
                exitCode: 78
            )
        }

        guard dryRun || fileManager.fileExists(atPath: managedMount.imagePath) else {
            throw CommandError("missing sparsebundle: \(managedMount.imagePath)", exitCode: 78)
        }

        actions.append(contentsOf: try releaseStaleAttachments(for: managedMount, attachments: attachments, dryRun: dryRun))
        actions.append(
            contentsOf: try prepareMountpoint(
                managedMount,
                dryRun: dryRun,
                rollback: rollback
            )
        )
        actions += try checkAfterLoss(managedMount, config: config, dryRun: dryRun)
        let command = images.attachCommand(imagePath: managedMount.imagePath, mountPoint: managedMount.mountPoint, readOnly: managedMount.readOnlyRuntime)
        actions.append(command.map(\.shellQuoted).joined(separator: " "))
        if !dryRun {
            let wasOwed = isCheckOwed(managedMount, config: config)
            // Before the attach, because the disk can go away right after it.
            markInUse(managedMount, config: config)
            markRuntimesUnseen(managedMount, config: config)
            var ranOut = false
            do {
                try images.attach(imagePath: managedMount.imagePath, mountPoint: managedMount.mountPoint, readOnly: managedMount.readOnlyRuntime) {
                    ranOut = true
                    return try state.attachments().contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint)
                }
            } catch {
                // macOS can finish an attach after its command was stopped, so then the mark stays. After a
                // clear refusal it goes: a check for each try would wake the agent, which tries again.
                let mayComeLate = ranOut || (error as? CommandError)?.exitCode == DiskImageTool.timedOut || (try? PowerWindow.check()) == nil
                if !mayComeLate, (try? state.attachments().attachments(of: managedMount.imagePath).isEmpty) == true {
                    takeBackMark(managedMount, wasOwed: wasOwed, config: config)
                }
                throw error
            }
            if managedMount.readOnlyRuntime {
                do { _ = try verifiedMountedIDs(mounts: [managedMount]) }
                catch {
                    _ = try unmount(managedMount: managedMount, dryRun: false, unlock: false)
                    throw error
                }
            }
            forgetUnanswered(managedMount, config: config)
            if managedMount.id == "runtimes" { showRuntimesToService(config) }
            onAttach(managedMount.id)
        }
        return actions
    }

    /// An image that is attached but not mounted where it belongs blocks the next attach.
    /// It is ejected without force: a leftover of an unplug goes away like that (seen on a
    /// disposable image), and an image that someone is repairing or has open somewhere else
    /// makes this fail instead of being cut off.
    /// A disk that returned at another place can leave the image of the last place behind. Its
    /// file is gone, but macOS still knows the image and mounts nothing from a second one.
    private func releaseStaleAttachments(
        for managedMount: ManagedMount,
        attachments: [DiskImageAttachment],
        dryRun: Bool
    ) throws -> [String] {
        var actions: [String] = []
        let ours = attachments.attachments(of: managedMount, probe: probe)
        let root = root(of: managedMount)
        for attachment in attachments {
            let isLeftover = attachment.mountPoints.isEmpty && isGone(attachment.imagePath)
                && Self.isImage(attachment.imagePath, of: managedMount, root: root)
            guard isLeftover || ours.contains(attachment),
                  !attachment.mountPoints.contains(where: { PathMatching.same($0, managedMount.mountPoint) }) else { continue }
            actions.append(contentsOf: try eject(attachment, force: false, dryRun: dryRun))
        }
        return actions
    }

    /// The root that a managed image lives under: its path minus the fixed part below "Xcode".
    private func root(of managedMount: ManagedMount) -> String {
        // Images are in one of two folders of the disk, whose own path can hold the same names.
        let image = managedMount.imagePath
        let ends = ["/Xcode/", "/Tools/"].compactMap { image.range(of: $0, options: .backwards)?.lowerBound }
        return ends.max().map { String(image[..<$0]) } ?? image
    }

    /// Forced, so the caller has proven that the mount is dead.
    private func cutOff(_ attachments: [DiskImageAttachment], of mount: ManagedMount, config: StorageConfig) throws -> [String] {
        var actions: [String] = []
        markForCheck([mount], config: config)
        for attachment in attachments {
            try stopZombies(in: mount, attachment: attachment)
            guard try state.attachments().contains(attachment) else { continue }
            actions += try eject(attachment, force: true, dryRun: false)
        }
        return actions
    }

    /// After a quick unplug and replug a folder can still be from the old connection. Nothing in it can be
    /// saved or closed any more. False when it works, or when that is not certain.
    func cutOffIfDead(_ mount: ManagedMount, config: StorageConfig) -> Bool {
        do {
            let ours = try state.attachments().attachments(of: mount.imagePath).filter { !$0.mountPoints.isEmpty }
            guard !ours.isEmpty,
                  ours.allSatisfy({ $0.mountPoints.allSatisfy { PathMatching.same($0, mount.mountPoint) } }),
                  probe.isDead(mountPoint: mount.mountPoint) else { return false }
            _ = try cutOff(ours, of: mount, config: config)
        } catch {
            logger.error("cannot release the dead mount \(mount.id, privacy: .public): \(describe(error), privacy: .public)")
            return false
        }
        onStep?("The last changes in \(mount.id) may be lost, because the SSD was disconnected without an eject")
        return true
    }

    /// Called only after proving this managed image dead. Never query a bare device
    /// directory: opening a device set can itself cause CoreSimulator to write there.
    private func stopZombies(in mount: ManagedMount, attachment: DiskImageAttachment) throws {
        guard mount.isDeviceSet, try state.mounts().entry(at: mount.mountPoint) != nil,
              try state.attachments().contains(attachment) else { return }
        do {
            // The SSD is gone, so only an Xcode of this Mac can help.
            var prep = preparation(StorageConfig(root: root(of: mount), home: "/"), mounts: [])
            prep.timeout = 5
            try prep.stopSimulators(at: mount.mountPoint)
        } catch {
            // CoreSimulator can no longer read the set. Do not trap a dead image
            // indefinitely or try an unscoped shutdown against another set.
            logger.error("dead device set shutdown failed: \(describe(error), privacy: .public)")
        }
    }

    func eject(_ attachment: DiskImageAttachment, force: Bool, dryRun: Bool) throws -> [String] {
        guard let device = attachment.wholeDisk ?? attachment.devices.first else {
            throw CommandError("attached image has no device to eject: \(attachment.imagePath)", exitCode: 70)
        }
        if !dryRun {
            try PowerWindow.check()
            do {
                try releaser.release(attachment, device: device, force: force)
            } catch {
                // A dead attachment can vanish by itself between the listing and the eject.
                let stillAttached = try state.attachments().attachments(of: attachment.imagePath)
                    .contains { $0.devices.contains(device) }
                if stillAttached {
                    let location = attachment.mountPoints.isEmpty ? "" : " (mounted at \(attachment.mountPoints.joined(separator: ", ")))"
                    throw CommandError(
                        "cannot release \(attachment.imagePath)\(location): \(describe(error))",
                        exitCode: (error as? CommandError)?.exitCode ?? 70
                    )
                }
            }
        }
        if force, !dryRun { onForcedRelease?(attachment) }
        return [releaser.plan(attachment, device: device, at: nil, force: force)]
    }

    func unmount(managedMount: ManagedMount, dryRun: Bool, unlock: Bool = true) throws -> [String] {
        try rejectSymlink(managedMount.mountPoint)
        guard let attachment = try release.attachment(of: managedMount) else {
            return ["not mounted \(managedMount.mountPoint.shellQuoted)"] + (unlock ? try unlockMountpoint(managedMount, dryRun: dryRun) : [])
        }
        try PowerWindow.check()
        if !dryRun {
            endSimulatorService(using: [managedMount])
            try release.release(managedMount, deadline: .now + .seconds(ejectPatience))
        }
        let plan = releaser.plan(attachment, device: attachment.wholeDisk ?? "", at: managedMount.mountPoint, force: false)
        return [plan] + (unlock ? try unlockMountpoint(managedMount, dryRun: dryRun) : [])
    }

    /// Closes a group with the engine and attempts every image. `closed` gets the id of each one that
    /// is gone, at once, while this call waits. Returns the first failure.
    func unmount(
        _ mounts: [ManagedMount], dryRun: Bool, unlock: Bool = true, closed: @escaping (String) throws -> Void = { _ in }
    ) -> (actions: [String], failures: [String: Error], first: Error?) {
        let mounts = mounts.detachOrder
        let group = GroupClose()
        // Says what will happen, and refuses what is not ours, before anything is closed.
        for mount in mounts {
            group.run(mount.id) { try unmount(managedMount: mount, dryRun: true, unlock: false) }
        }
        // The engine does not see a refused folder, so its rule about what simulators use is kept here too.
        if mounts.contains(where: { $0.isDeviceSet && group.failures[$0.id] != nil }) {
            for mount in mounts where mount.isUsedBySimulators && group.failures[mount.id] == nil {
                group.run(mount.id) { throw ManagedRelease.isNeeded(mount) }
            }
        }
        let ready = mounts.filter { group.failures[$0.id] == nil }
        if dryRun {
            for mount in ready where unlock { group.run(mount.id) { try unlockMountpoint(mount, dryRun: true) } }
        } else {
            let finish: (ManagedRelease.Outcome) -> Void = { outcome in
                group.run(outcome.id) {
                    if let error = outcome.error { throw error }
                    let mount = ready.first { $0.id == outcome.id }
                    let lines = try mount.map { unlock ? try unlockMountpoint($0, dryRun: false) : [] } ?? []
                    try closed(outcome.id)
                    return lines
                }
            }
            let callback = WhileWaiting(call: finish)
            endSimulatorService(using: ready)
            _ = release.release(ready, patience: .seconds(ejectPatience)) { callback.call($0) }
        }
        return (mounts.flatMap { group.lines[$0.id] ?? [] }, group.failures, mounts.compactMap { group.failures[$0.id] }.first)
    }

    /// On a folder that did not exist before the install. The mounted image hides it.
    private static let madeHere = "io.github.rudironsoni.macos-offload.made-here"

    /// After uninstall the folder is an ordinary folder on the internal disk again. One that the
    /// install made leaves, because a tool can behave differently when its folder exists.
    private func unlockMountpoint(_ managedMount: ManagedMount, dryRun: Bool) throws -> [String] {
        guard fileManager.fileExists(atPath: managedMount.mountPoint), !isSymlink(managedMount.mountPoint) else {
            return []
        }
        if !dryRun {
            // Only a bare folder: never change the root of a volume that is still mounted here.
            guard try state.mounts().entry(at: managedMount.mountPoint) == nil,
                  try fileManager.contentsOfDirectory(atPath: managedMount.mountPoint).isEmpty,
                  try fileManager.attributesOfItem(atPath: managedMount.mountPoint)[.posixPermissions] as? Int == Self.lockedMode else {
                return []
            }
            // rmdir never removes a folder with anything in it.
            if getxattr(managedMount.mountPoint, Self.madeHere, nil, 0, 0, XATTR_NOFOLLOW) >= 0, rmdir(managedMount.mountPoint) == 0 {
                return ["Remove the empty folder \(managedMount.mountPoint)"]
            }
            let mode = Int(managedMount.requiredMode, radix: 8) ?? 0o755
            try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: managedMount.mountPoint)
        }
        // The mark of a folder that the install made is hidden while the image is mounted.
        let leaves = dryRun ? ", or remove it if the install made it and it is empty" : ""
        return ["chmod \(managedMount.requiredMode) \(managedMount.mountPoint.shellQuoted)" + leaves]
    }

    final class AdditionRollback {
        /// Nil for a first install.
        let previous: MountConfiguration?
        let additions: Set<String>
        var prepared: [(mount: ManagedMount, mode: Int?)] = []

        let resolved: StorageConfig
        let wasReady: Bool

        init(previous: MountConfiguration?, additions: Set<String>, resolved: StorageConfig, wasReady: Bool) {
            self.previous = previous
            self.additions = additions
            self.resolved = resolved
            self.wasReady = wasReady
        }
    }

    /// `settled` means that the saved state is right again and needs no failure snapshot.
    private func rollbackAdditions(_ rollback: AdditionRollback, config: StorageConfig) -> (message: String, settled: Bool) {
        var retained: Set<String> = []
        var failures: [String] = []
        for (mount, mode) in rollback.prepared.reversed() {
            let path = mount.mountPoint
            do {
                try rejectSymlink(path)
                _ = try unmount(managedMount: mount, dryRun: false)
                guard try state.mounts().entry(at: path) == nil else {
                    throw CommandError("still mounted at \(path)")
                }
                if let mode {
                    try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
                }
            } catch {
                retained.insert(mount.id)
                failures.append("\(mount.id) needs recovery: \(describe(error))")
            }
        }
        do {
            if let previous = rollback.previous {
                let current = try Components.installedIDs(saved: previous)
                let ids = Components.all.map(\.id).filter { current.contains($0) || retained.contains($0) }
                let saved = retained.isEmpty ? previous : previous.with(components: ids, profile: nil)
                try MountLifecycleFiles.write(configuration: saved, config: config, fileManager: fileManager)
            } else if retained.isEmpty {
                try unlinkRecord(config.mountStatePath)
                try unlinkRecord(config.mountConfigurationPath)
            } else if (try? MountOperation.requireClear(config)) != nil {
                // Keep the whole selection. A shorter list would make a plain retry succeed
                // without the rest of what was asked for. With a journal, recovery decides.
                failures.append("The selection stays recorded. Close the tool that uses the image and run mounts repair.")
            }
        } catch {
            failures.append("could not restore the previous component list: \(describe(error))")
        }
        guard failures.isEmpty else { return ("\n" + failures.joined(separator: "\n"), false) }
        guard let previous = rollback.previous else {
            return ("\nRolled back the first install. Images created on the SSD were kept.", true)
        }
        let message = "\nRolled back the additions."
        guard rollback.wasReady else { return (message, false) }
        do {
            let ids = try Components.installedIDs(saved: previous)
            let mounts = Components.mounts(ids: ids, config: rollback.resolved)
            let verified = try verifiedMountedIDs(mounts: mounts)
            try writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(
                state: .ready, rootPath: rollback.resolved.root,
                volumeUUID: previous.volumeUUID, mountedIDs: verified
            ), config: config)
            return (message, true)
        } catch {
            return (message + "\nPrevious install could not be verified: \(describe(error))", false)
        }
    }

    private func prepareMountpoint(
        _ managedMount: ManagedMount,
        dryRun: Bool,
        rollback: AdditionRollback?
    ) throws -> [String] {
        let parent = URL(fileURLWithPath: managedMount.mountPoint).deletingLastPathComponent().path
        var actions = ["mkdir -p \(parent.shellQuoted)"]
        if !dryRun {
            try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }

        var originalMode: Int?
        if fileManager.fileExists(atPath: managedMount.mountPoint) {
            originalMode = try fileManager.attributesOfItem(atPath: managedMount.mountPoint)[.posixPermissions] as? Int
            if !dryRun, try !fileManager.contentsOfDirectory(atPath: managedMount.mountPoint).isEmpty {
                throw CommandError(
                    "refusing runtime reconciliation because mountpoint contains data: \(managedMount.mountPoint)",
                    exitCode: 78
                )
            }
        }

        if let rollback, rollback.additions.contains(managedMount.id) {
            rollback.prepared.append((managedMount, originalMode))
        }
        let lockedMode = String(Self.lockedMode, radix: 8)
        actions.append("mkdir -p \(managedMount.mountPoint.shellQuoted)")
        actions.append("chmod 0\(lockedMode) \(managedMount.mountPoint.shellQuoted)")

        if !dryRun {
            try fileManager.createDirectory(atPath: managedMount.mountPoint, withIntermediateDirectories: true)
            if let rollback, rollback.additions.contains(managedMount.id) {
                // A migration has moved the user's folder aside. That one did exist.
                if originalMode == nil, leftovers(of: managedMount, config: rollback.resolved).isEmpty {
                    _ = setxattr(managedMount.mountPoint, Self.madeHere, "1", 1, 0, XATTR_NOFOLLOW)
                } else {
                    _ = removexattr(managedMount.mountPoint, Self.madeHere, XATTR_NOFOLLOW)
                }
            }
            try fileManager.setAttributes([.posixPermissions: Self.lockedMode], ofItemAtPath: managedMount.mountPoint)
        }

        return actions
    }

    private func installLaunchd(config: StorageConfig, toolPath: String, scope: LaunchdScope, load: Bool, dryRun: Bool) throws -> [String] {
        let templates = MountLaunchdTemplates(config: config, toolPath: toolPath)
        var actions: [String] = []

        if scope == .user || scope == .all {
            let directory = URL(fileURLWithPath: config.mountUserLaunchAgentPath).deletingLastPathComponent().path
            actions.append("mkdir -p \(directory.shellQuoted)")
            actions.append("write \(config.mountUserLaunchAgentPath.shellQuoted)")
            actions.append("chmod 0644 \(config.mountUserLaunchAgentPath.shellQuoted)")
            if !dryRun {
                try validatePlist(templates.userAgentPlist, name: "mount user LaunchAgent")
                try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try templates.userAgentPlist.write(toFile: config.mountUserLaunchAgentPath, atomically: true, encoding: .utf8)
                try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.mountUserLaunchAgentPath)
            }

            if load {
                actions.append("launchctl bootout \(agentTarget(config)) || true")
                actions.append("launchctl bootstrap gui/\(getuid()) \(config.mountUserLaunchAgentPath.shellQuoted)")
                if !dryRun { try startAgent(config: config) }
            }
        }

        return actions
    }

    private func symlinkCheck(_ managedMount: ManagedMount) -> DoctorCheck {
        if isSymlink(managedMount.mountPoint) {
            return DoctorCheck(.fail, "Mount \(managedMount.id) mountpoint is not a symlink", detail: managedMount.mountPoint)
        }
        return DoctorCheck(.pass, "Mount \(managedMount.id) mountpoint is not a symlink", detail: managedMount.mountPoint)
    }

    private func imageCheck(_ managedMount: ManagedMount) -> DoctorCheck {
        if managedMount.readOnlyRuntime { return pathExists(managedMount.imagePath, label: "Apple runtime DMG exists") }
        if fileManager.fileExists(atPath: managedMount.imagePath) {
            return DoctorCheck(.pass, "Mount \(managedMount.id) sparsebundle exists", detail: managedMount.imagePath)
        }
        return DoctorCheck(.fail, "Mount \(managedMount.id) sparsebundle missing", detail: managedMount.imagePath)
    }

    private func mountCheck(_ managedMount: ManagedMount, mounts: [MountEntry]) -> DoctorCheck {
        guard let entry = mounts.entry(at: managedMount.mountPoint) else {
            return DoctorCheck(.fail, "Mount \(managedMount.id) is mounted at \(managedMount.mountPoint)")
        }
        if entry.ownersIgnored {
            return DoctorCheck(.fail, "Mount \(managedMount.id) mount is owners-enabled", detail: entry.summary)
        }
        return DoctorCheck(.pass, "Mount \(managedMount.id) is mounted at \(managedMount.mountPoint)", detail: entry.summary)
    }

    private func apfsCheck(_ managedMount: ManagedMount, mounts: [MountEntry]) -> DoctorCheck {
        let label = "Mount \(managedMount.id) filesystem is APFS"
        return mounts.entry(at: managedMount.mountPoint)?.fileSystem == "apfs"
            ? DoctorCheck(.pass, label) : DoctorCheck(.fail, label, detail: managedMount.mountPoint)
    }

    private func ownersCheck(_ managedMount: ManagedMount, mounts: [MountEntry]) -> DoctorCheck {
        let label = "Mount \(managedMount.id) owners are enabled"
        return mounts.entry(at: managedMount.mountPoint)?.ownersIgnored == false
            ? DoctorCheck(.pass, label) : DoctorCheck(.fail, label, detail: managedMount.mountPoint)
    }

    private func backendCheck(_ managedMount: ManagedMount, attachments: [DiskImageAttachment]) -> DoctorCheck {
        if attachments.show(managedMount, probe: probe) {
            return DoctorCheck(.pass, "Mount \(managedMount.id) uses configured sparsebundle", detail: managedMount.imagePath)
        }
        if managedMount.id == "devices", isPhysicalExternalAPFS(managedMount.mountPoint) {
            return DoctorCheck(
                .fail,
                "Mount devices uses supported CoreSimulator backend",
                detail: "physical external APFS volumes can block CoreSimulator writes; mount \(managedMount.imagePath) at \(managedMount.mountPoint)"
            )
        }
        return DoctorCheck(.fail, "Mount \(managedMount.id) uses configured sparsebundle", detail: managedMount.imagePath)
    }

    private func isPhysicalExternalAPFS(_ mountPoint: String) -> Bool {
        guard let volume = try? VolumeInfo.read(mountPoint, runner: runner), volume.isAPFS else {
            return false
        }

        let diskProtocol = volume.BusProtocol ?? ""

        if diskProtocol.localizedCaseInsensitiveContains("Disk Image") {
            return false
        }

        let physicalExternalProtocols = ["USB", "Thunderbolt", "FireWire"]
        if physicalExternalProtocols.contains(where: { diskProtocol.localizedCaseInsensitiveContains($0) }) {
            return true
        }

        return !diskProtocol.isEmpty && volume.Internal == false
    }

    private func pathExists(_ path: String, label: String) -> DoctorCheck {
        fileManager.fileExists(atPath: path)
            ? DoctorCheck(.pass, label, detail: path)
            : DoctorCheck(.fail, label, detail: path)
    }

    private func executableExists(_ path: String, label: String) -> DoctorCheck {
        fileManager.isExecutableFile(atPath: path)
            ? DoctorCheck(.pass, label, detail: path)
            : DoctorCheck(.fail, label, detail: path)
    }

    func rejectSymlink(_ path: String) throws {
        if let marker = path.range(of: "/Library/Developer/", options: .backwards) ?? path.range(of: "/Library/Caches/", options: .backwards) {
            let home = String(path[..<marker.lowerBound])
            try Components.refuseLink(at: (path as NSString).deletingLastPathComponent, below: home)
        }
        if isSymlink(path) {
            throw CommandError("mountpoint must not be a symlink: \(path)", exitCode: 78)
        }
    }

    private func isSymlink(_ path: String) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: path)) != nil
    }

    func runOrThrow(_ command: [String], timeoutSeconds: TimeInterval = 300) throws {
        try PowerWindow.check()
        guard let executable = command.first else {
            throw CommandError("empty command")
        }
        let result = try runner.run(executable, arguments: Array(command.dropFirst()), environment: [:],
                                    timeoutSeconds: timeoutSeconds)
        guard result.succeeded else {
            let detail = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw CommandError(detail.isEmpty ? "command failed: \(command.joined(separator: " "))" : detail)
        }
    }

    private func validatePlist(_ plist: String, name: String) throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("macos-offload-\(UUID().uuidString).plist")
        try plist.write(to: url, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: url)
        }
        let result = try runner.run("/usr/bin/plutil", arguments: ["-lint", url.path], environment: [:])
        guard result.succeeded else {
            throw CommandError("\(name) plist validation failed")
        }
    }

    func describe(_ error: Error) -> String {
        (error as? CommandError)?.message ?? error.localizedDescription
    }
}

private final class GroupClose {
    private(set) var lines: [String: [String]] = [:]
    private(set) var failures: [String: Error] = [:]

    func run(_ id: String, _ work: () throws -> [String]) {
        do { lines[id, default: []] += try work() } catch { failures[id] = failures[id] ?? error }
    }
}

/// The engine calls one at a time, and its caller waits until the last call is over. So what this
/// captures never runs twice at once.
struct WhileWaiting: @unchecked Sendable {
    let call: (ManagedRelease.Outcome) -> Void
}
