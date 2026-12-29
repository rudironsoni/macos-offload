import Foundation
import OSLog

/// Called on the agent's serial queue. The file lock also excludes install, restore and eject.
final class AgentLifecycle {
    private let config: StorageConfig
    private let actions: MountActions
    private let flusher: MountFlusher
    private let logger = Logger(subsystem: "io.github.rudironsoni.macos-offload", category: "mount-agent")
    private var warnedSelection = false
    private var warnedWrongDisk = false
    private var notified: Set<String> = []
    private var runtimes: [String: Set<String>] = [:]
    private var missing: [String: Set<String>] = [:]
    private var identity: String?
    /// The disk was ready, and nobody has been told yet that it is gone.
    private var wasReady: Bool
    private var lost: String?
    private var refusal: String?
    private var stuck: String?
    /// What was mounted at the end of the last round. An image says itself that nobody closed it. While
    /// its disk is away nobody can ask it, and after a restart of the Mac its answer is too old.
    private var seen: Set<String> = []
    private let cutOff = CutOffMounts()
    /// This agent had the lock and found the journal of an operation that ended halfway.
    private var interrupted = false
    /// After a start or a wake the disk can still be on its way.
    private let grace: TimeInterval
    private var quietUntil: Date
    private let lockTimeout: TimeInterval
    private(set) var sleeping = false

    init(config: StorageConfig, actions: MountActions, flusher: MountFlusher, grace: TimeInterval = 60,
         lockTimeout: TimeInterval = 180) {
        self.config = config
        var actions = actions
        actions.onForcedRelease = { [cutOff] in cutOff.add($0) }
        self.actions = actions
        self.flusher = flusher
        self.grace = grace
        self.lockTimeout = lockTimeout
        quietUntil = Date() + grace
        let state = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.state
        wasReady = state == .ready || state == .sleeping
    }

    /// What status needs to know about this process, and the macOS build to compare with later.
    static func recordStart(_ config: StorageConfig) {
        guard let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default),
              !saved.rootPath.isEmpty else { return }
        try? AgentRecord.write(config)
        if DoctorRecord.load(config) == nil { try? DoctorRecord.write(config) }
    }

    func reconcile() throws {
        guard !sleeping else { return }
        interrupted = false
        do {
            try reconcileMounts()
            refusal = nil
            stuck = nil
            if let loss = takeLoss() { _ = notify(loss, title: "SSD was disconnected") }
            announceUpdate()
        } catch {
            announceRefusal(error)
            throw error
        }
    }

    private func reconcileMounts() throws {
        try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: lockTimeout) {
            do { try MountOperation.requireClear(config) } catch {
                interrupted = true
                throw error
            }
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else {
                return
            }
            if identity != saved.volumeUUID {
                runtimes.removeAll()
                missing.removeAll()
                notified.removeAll()
                seen.removeAll()
                identity = saved.volumeUUID
            }
            forgetEjectedDisk()
            let settings = XcodesSettings(config: actions.effectiveConfig(config), runner: actions.runner)
            do { try settings.refresh() }
            catch { logger.error("login environment refresh failed: \(String(describing: error), privacy: .public)") }
            let mounts = try ManagedMounts.installed(config: config)
            let before = try actions.state.mounts()
            // An eject of ours takes the image out of the snapshot first.
            let recorded = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.mountedIDs ?? []
            actions.markForCheck(mounts.filter {
                seen.contains($0.id) && recorded.contains($0.id) && before.entry(at: $0.mountPoint) == nil
                    && !FileManager.default.fileExists(atPath: actions.effectiveConfig(config).root)
            }, config: config)
            defer {
                if let table = try? actions.state.mounts() {
                    seen = Set(mounts.filter { table.entry(at: $0.mountPoint) != nil }.map(\.id))
                }
            }
            do {
                _ = try actions.reconcileLocked(config: config, dryRun: false, createImages: false, selection: nil)
            } catch {
                try PowerWindow.check()
                announceDisconnect(error, saved: saved)
                if !warnedSelection, let warning = XcodesCompatibilityActions(runner: actions.runner).selectionWarning(config) {
                    warnedSelection = notify(warning.humanLine)
                }
                if actions.describe(error).contains("volume UUID mismatch") {
                    if !warnedWrongDisk {
                        warnedWrongDisk = notify("Unexpected disk at the configured path. Connect the original SSD and check mounts status.")
                    }
                } else {
                    notifyConflicts(mounts)
                }
                // A part that stays broken must not keep the simulators of the others from this.
                do { try lookAfterSimulators(before: before, saved: saved) } catch let other {
                    try PowerWindow.check()
                    logger.error("simulators were not checked: \(self.actions.describe(other), privacy: .public)")
                }
                throw error
            }
            wasReady = true
            lost = nil
            warnedSelection = false
            warnedWrongDisk = false
            notified.removeAll()
            try lookAfterSimulators(before: before, saved: saved)
        }
        try actions.requireFolders(config)
    }

    /// After a mount round. `before` is the mount table from before it.
    private func lookAfterSimulators(before: [MountEntry], saved: MountConfiguration) throws {
        let now = try actions.state.mounts()
        // Without a set there is no reason to look for the disk.
        guard try ManagedMounts.installed(config: config).contains(where: { $0.isDeviceSet && now.entry(at: $0.mountPoint) != nil }) else { return }
        let current = try actions.resolvedConfig(config)
        let installed = try ManagedMounts.installed(config: current)
        let sets = installed.filter { $0.isDeviceSet && now.entry(at: $0.mountPoint) != nil }
        for mount in sets where before.entry(at: mount.mountPoint) != now.entry(at: mount.mountPoint) {
            // A fresh attach already refreshes CoreSimulator's view.
            forget(mount.id)
            stopOutlivedSimulators(mount, prep: actions.preparation(current, mounts: installed))
        }
        try checkRuntimes(sets, current: current, saved: saved)
    }

    /// Local writers and CoreSimulator registrations need not generate a disk
    /// event. Check those two cases without reattaching or probing every image.
    func poll() throws {
        guard !sleeping else { return }
        try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 1) {
            try MountOperation.requireClear(config)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else { return }
            let mounts = try ManagedMounts.installed(config: config)
            let table = try actions.state.mounts()
            if mounts.contains(where: { table.entry(at: $0.mountPoint) == nil }) {
                deliverDisconnect()
                notifyConflicts(mounts)
            } else {
                notified.removeAll()
            }
            // One part that is away says nothing about the others.
            let ids = mounts.filter { $0.isDeviceSet && table.entry(at: $0.mountPoint) != nil }.map(\.id)
            guard saved.volumeUUID == identity, !ids.isEmpty else { return }
            let current = try actions.resolvedConfig(config)
            let sets = try ManagedMounts.installed(config: current).filter { ids.contains($0.id) }
            _ = try actions.verifiedMountedIDs(mounts: sets)
            try checkRuntimes(sets, current: current, saved: saved)
        }
    }

    static func repairCommand(_ config: StorageConfig) -> String {
        "macos-offload mounts repair --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) --scope user --backup-only"
    }

    /// An eject of this tool leaves a waiting state without an error. That one is no surprise.
    private func forgetEjectedDisk() {
        guard let snapshot = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default),
              snapshot.state == .waitingForVolume, snapshot.lastError == nil else { return }
        wasReady = false
        lost = nil
    }

    private func announceDisconnect(_ error: Error, saved: MountConfiguration) {
        if wasReady, let check = actions.offlineCheck(error, config: config) {
            wasReady = false
            lost = check.label.contains("locked") ? check.label : actions.disconnectedMessage(config: config, saved: saved)
        }
        if let loss = takeLoss() { lost = [lost, loss].compactMap { $0 }.joined(separator: " ") }
        deliverDisconnect()
    }

    /// A forced release cuts off what the last flush did not save.
    private func takeLoss() -> String? {
        let folders = cutOff.take()
        guard !folders.isEmpty else { return nil }
        let ids = ManagedMounts.catalogue(config: config).filter { mount in folders.contains { PathMatching.same($0, mount.mountPoint) } }
        logger.error("cut off dead mounts: \(folders.joined(separator: ", "), privacy: .public)")
        return "The last changes in \(ids.map(\.id).joined(separator: ", ")) may be lost. Next time eject the SSD first."
    }

    /// The disk is there, and trying again for a minute did not help.
    func announceStuck(_ error: Error) {
        guard (error as? CommandError)?.exitCode != 78, !interrupted else { return }
        let failures = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)?.failures ?? [:]
        let parts = failures.isEmpty ? "its folders" : failures.keys.sorted().joined(separator: ", ")
        let reason = actions.describe(error).split(separator: "\n").first.map(String.init) ?? ""
        let message = "The SSD is connected, but \(parts) cannot be mounted. \(reason)\nRun macos-offload mounts status "
            + "--root \(config.root.shellQuoted) --home \(config.home.shellQuoted)"
        guard stuck != parts, notify(message) else { return }
        stuck = parts
    }

    private func deliverDisconnect() {
        guard let message = lost, Date() >= quietUntil else { return }
        if notify(message, title: message.contains("locked") ? "SSD locked" : "SSD disconnected") { lost = nil }
    }

    /// Something that the user has to end first. The folders stay locked until then.
    private func announceRefusal(_ error: Error) {
        guard (try? PowerWindow.check()) != nil else { return }
        let place = "--root \(config.root.shellQuoted) --home \(config.home.shellQuoted)"
        let message: String
        if interrupted {
            message = "An operation was interrupted, and its folders stay locked. Run macos-offload mounts recover " + place
        } else if let hint = actions.privacyHint(error, config: config) {
            message = hint
        } else if (error as? CommandError)?.exitCode == 78, notified.isEmpty, !warnedWrongDisk {
            let reason = actions.describe(error).split(separator: "\n").first.map(String.init) ?? "The folders stay locked."
            message = reason + "\nRun macos-offload mounts status " + place
        } else { return }
        guard refusal != message else { return }
        if notify(message) { refusal = message }
    }

    private func announceUpdate() {
        guard DoctorRecord.isOutdated(config), var record = DoctorRecord.load(config),
              record.announced != DoctorRecord.currentBuild,
              notify("macOS was updated. Run macos-offload doctor to check the SSD.", title: "macos-offload") else { return }
        record.announced = DoctorRecord.currentBuild
        try? DoctorRecord.write(config, build: record.build, announced: record.announced)
    }

    private func notifyConflicts(_ mounts: [ManagedMount]) {
        guard let ids = actions.localFiles(mounts, config: config) else { return }
        let conflicts = Set(ids)
        notified.formIntersection(conflicts)
        guard !conflicts.isSubset(of: notified) else { return }
        let warning = MountActions.localFilesWarning(ids, config: config)
        if notify(warning.label + ". " + warning.detail) { notified = conflicts }
    }

    func notify(_ message: String, title: String = "macos-offload needs repair") -> Bool {
        logger.error("\(message, privacy: .public)")
        // User paths are an argument, never interpolated into AppleScript source.
        let script = """
        on run argv
            display notification (item 1 of argv) with title (item 2 of argv)
        end run
        """
        do {
            let result = try actions.runner.run("/usr/bin/osascript", arguments: ["-e", script, "--", message, title],
                                                environment: [:], timeoutSeconds: 5)
            guard result.succeeded else { throw CommandError(result.stderr) }
            return true
        } catch {
            logger.error("notification failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func sleep(deadline: ContinuousClock.Instant = .now + .seconds(10),
               valid: @escaping @Sendable () -> Bool = { true }) throws {
        sleeping = true
        forgetEjectedDisk()
        guard .now < deadline else { return }
        let window = PowerWindow(deadline: deadline, valid: valid)
        try PowerWindow.$current.withValue(window) {
            try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 1) {
                try MountOperation.requireClear(config)
                guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else { return }
                let previous = MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)
                var report = SleepReport(volumeUUID: saved.volumeUUID, startedAt: Date())
                // Until they are detached. The SSD can be gone already, and then this says what was lost.
                var ids = previous?.mountedIDs ?? []
                func record(_ error: String? = nil) throws {
                    var snapshot = MountLifecycleSnapshot(state: .sleeping, rootPath: config.root,
                        volumeUUID: saved.volumeUUID, mountedIDs: ids, lastError: error)
                    snapshot.lastSleep = report
                    try actions.writeLifecycleSnapshot(snapshot: snapshot, config: config)
                }
                // A restart or stalled system call must leave an explicit incomplete result.
                try record()
                do {
                    let current = try actions.resolvedConfig(config)
                    let mounts = try ManagedMounts.installed(config: current)
                    let table = try actions.state.mounts()
                    let active = mounts.filter { table.entry(at: $0.mountPoint) != nil }
                    ids = try actions.verifiedMountedIDs(mounts: active)
                    var issues: [String] = []
                    let attached = try actions.state.attachments()
                    for mount in mounts where !ids.contains(mount.id) {
                        if !attached.attachments(of: mount, probe: actions.probe).isEmpty {
                            report.components[mount.id] = "unmounted, image still attached"
                            issues.append("\(mount.id) still attached")
                        } else {
                            report.components[mount.id] = "already detached"
                        }
                    }
                    guard !active.isEmpty else {
                        // Tool stores and installer downloads write directly to the SSD.
                        try PowerWindow.check()
                        if let error = flusher.sync(current.root).error { throw CommandError(error) }
                        report.summary = issues.isEmpty ? "no mounted images, backing volume flushed" : "partial, images still attached"
                        return try record(issues.isEmpty ? nil : issues.joined(separator: ", "))
                    }
                    for mount in active {
                        report.components[mount.id] = mount.readOnlyRuntime ? "read-only, detach unconfirmed" : "flush unconfirmed"
                    }
                    try record()
                    let results = try flusher.flush(config: current)
                    for mount in active where !mount.readOnlyRuntime {
                        guard let result = results.first(where: { $0.path == mount.mountPoint }), result.error == nil else {
                            throw CommandError("sleep flush failed for \(mount.id)")
                        }
                        report.components[mount.id] = "flushed, detach unconfirmed"
                    }
                    guard active.allSatisfy(\.readOnlyRuntime) || results.contains(where: { $0.path == current.root && $0.error == nil }) else {
                        throw CommandError("sleep flush failed for \(current.root)")
                    }
                    try record()
                    let prep = actions.preparation(current, mounts: mounts)
                    let busy = try prep.busyComponents()
                    // A fifth of the time belongs to the last flush.
                    let start = ContinuousClock.now
                    let time: Duration = start.duration(to: deadline)
                    let closing: ContinuousClock.Instant = start + time * 4 / 5
                    var failures: [String: String] = [:]
                    func close(_ group: [ManagedMount]) throws {
                        var broken: Error?
                        func finish(_ mount: ManagedMount, _ error: Error?) {
                            let prefix = mount.readOnlyRuntime ? "read-only" : "flushed"
                            if let error {
                                let issue = actions.describe(error)
                                report.components[mount.id] = prefix + ", detach unconfirmed (\(issue))"
                                failures[mount.id] = issue
                            } else {
                                ids.removeAll { $0 == mount.id }
                                report.components[mount.id] = prefix + " and detached"
                            }
                            do { try record() } catch { broken = broken ?? error }
                        }
                        var ready: [ManagedMount] = []
                        for mount in group {
                            try PowerWindow.check()
                            do {
                                guard ContinuousClock.now < closing else { throw CommandError("no time left to close it before sleep") }
                                try requireClosable(mount, active: active, ids: ids, busy: busy, prep: prep, current: current)
                                ready.append(mount)
                            } catch { finish(mount, error) }
                        }
                        // Images in use must leave time for all that come after them.
                        let turns = (ready.count + actions.release.width - 1) / actions.release.width
                        let left: Duration = ContinuousClock.now.duration(to: closing)
                        let share: Duration = left / (2 * max(1, turns))
                        let callback = WhileWaiting { outcome in
                            guard let mount = ready.first(where: { $0.id == outcome.id }) else { return }
                            let isLost = outcome.error == nil && !outcome.isClosed
                            finish(mount, isLost ? CommandError("it went away before it was closed") : outcome.error)
                        }
                        _ = actions.release.release(ready, deadline: closing, patience: min(.seconds(actions.ejectPatience), share)) { callback.call($0) }
                        if let broken { throw broken }
                        try PowerWindow.check()
                    }
                    // Simulators first, then the runtimes, then the Xcode that they use.
                    try close(active.filter { !$0.isRuntime && $0.id != "xcode-apps" })
                    try close(active.filter(\.isRuntime))
                    try close(active.filter { $0.id == "xcode-apps" })
                    issues += active.detachOrder.compactMap { mount in failures[mount.id].map { "\(mount.id) \($0)" } }
                    // Detaching can write more sparsebundle metadata to the SSD.
                    try PowerWindow.check()
                    guard try actions.resolvedConfig(config).root == current.root else {
                        throw CommandError("backing volume moved during sleep preparation")
                    }
                    try PowerWindow.check()
                    if let error = flusher.sync(current.root).error { throw CommandError(error) }
                    let remaining = try actions.state.mounts()
                    ids = active.filter { remaining.entry(at: $0.mountPoint) != nil }.map(\.id)
                    report.summary = issues.isEmpty ? "images detached, backing volume flushed" : "partial, backing volume flushed"
                    try record(issues.isEmpty ? nil : issues.joined(separator: ", "))
                } catch {
                    // Explicit eject requests sleep after the SSD has disappeared.
                    // A missing root is expected in that case, never proof by itself.
                    if let verified = previous?.verifiedEjectionAt, previous?.state == .waitingForVolume,
                       previous?.volumeUUID == saved.volumeUUID,
                       actions.describe(error).hasPrefix(MountActions.rootUnavailable) {
                        report.summary = "SSD ejection verified at \(verified.ISO8601Format())"
                        return try record()
                    }
                    report.summary = "incomplete, " + actions.describe(error)
                    try? record(report.summary)
                    throw error
                }
            }
        }
    }

    /// Why this image has to stay attached over a sleep.
    private func requireClosable(_ mount: ManagedMount, active: [ManagedMount], ids: [String], busy: [String: String],
                                 prep: EjectPreparation, current: StorageConfig) throws {
        try actions.rejectSymlink(mount.mountPoint)
        if mount.isRuntime || mount.id == "xcode-apps" {
            guard !active.contains(where: { $0.isDeviceSet && ids.contains($0.id) }) else {
                throw CommandError("a dependent simulator store is still busy")
            }
            for set in Components.mounts(ids: ["devices", "test-devices"], config: current) where !active.contains(set) {
                try StorageTransfer.checkPath(set.mountPoint, below: current.home)
                try prep.requireShutdown(at: set.mountPoint)
            }
        }
        if mount.id == "xcode-apps", let tool = try prep.processes().first(where: {
            PathMatching.isDescendant($0.path, of: mount.mountPoint)
        }) { throw CommandError("running from Xcode image: \(tool.path)") }
        if let tool = busy[mount.id] { throw CommandError("active session \(tool)") }
        if mount.isDeviceSet { try prep.requireShutdown(at: mount.mountPoint) }
        guard try actions.state.mounts().nested(under: mount.mountPoint).isEmpty else { throw CommandError("nested mounts") }
    }

    func wake() throws {
        sleeping = false
        quietUntil = Date() + grace
        try reconcile()
    }

    /// macOS 26 keeps a simulator running after its disk was pulled. It still writes to the dead disk,
    /// so what its apps save would be lost. Right after an attach, every running one is such a leftover.
    private func stopOutlivedSimulators(_ mount: ManagedMount, prep: EjectPreparation) {
        guard FileManager.default.fileExists(atPath: mount.mountPoint + "/device_set.plist") else { return }
        do { try prep.stopSimulators(at: mount.mountPoint) }
        catch {
            logger.error("cannot stop simulators from before the disconnection: \(self.actions.describe(error), privacy: .public)")
        }
    }

    private func forget(_ id: String) {
        runtimes[id] = nil
        missing[id] = nil
    }

    private struct Listing: Decodable {
        struct Runtime: Decodable { let identifier: String; let isAvailable: Bool }
        let runtimes: [Runtime]
    }

    private func available(at path: String, prep: EjectPreparation) throws -> Set<String> {
        guard let environment = prep.developer() else { throw LocalXcode.notFound }
        let result = try actions.runner.run("/usr/bin/xcrun",
            arguments: ["simctl"] + prep.profiles + ["--set", path, "list", "runtimes", "-j"], environment: environment, timeoutSeconds: 10)
        guard result.succeeded else { throw CommandError(result.stderr) }
        let listing = try JSONDecoder().decode(Listing.self, from: Data(result.stdout.utf8))
        return Set(listing.runtimes.filter(\.isAvailable).map(\.identifier))
    }

    private func checkRuntimes(_ sets: [ManagedMount], current: StorageConfig, saved: MountConfiguration) throws {
        let prep = actions.preparation(current, mounts: try ManagedMounts.installed(config: current))
        for mount in sets {
            let id = mount.id
            let path = mount.mountPoint
            guard FileManager.default.fileExists(atPath: path + "/device_set.plist") else { continue }
            // A failed listing is not evidence that a runtime disappeared.
            guard let live = try? available(at: path, prep: prep) else { continue }
            if let prior = runtimes[id] { missing[id, default: []].formUnion(prior.subtracting(live)) }
            runtimes[id] = live
            // Keep a return pending while the set is busy, but recheck that
            // the same runtime is still available before detaching anything.
            guard !missing[id, default: []].isDisjoint(with: live) else { continue }
            guard (try? prep.requireShutdown(at: path)) != nil,
                  try actions.state.mounts().nested(under: path).isEmpty else { continue }
            _ = try actions.verifiedMountedIDs(mounts: [mount])
            try actions.writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(state: .reconciling,
                rootPath: current.root, volumeUUID: saved.volumeUUID, mountedIDs: []), config: config)
            _ = try actions.unmount(managedMount: mount, dryRun: false, unlock: false)
            missing[id, default: []].subtract(live)
            _ = try actions.reconcileLocked(config: config, dryRun: false, createImages: false, selection: nil)
        }
    }
}

extension ManagedMount {
    var isDeviceSet: Bool { id == "devices" || id == "test-devices" }
}

private final class CutOffMounts: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [String] = []

    func add(_ attachment: DiskImageAttachment) { lock.withLock { folders += attachment.mountPoints } }
    func take() -> [String] {
        lock.withLock {
            defer { folders = [] }
            return folders
        }
    }
}
