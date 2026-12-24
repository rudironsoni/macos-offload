import Foundation
import OSLog

/// Called on the agent's serial queue. The file lock also excludes install, restore and eject.
final class AgentLifecycle {
    private let config: StorageConfig
    private let actions: MountActions
    private let flusher: MountFlusher
    private let logger = Logger(subsystem: "io.github.rudironsoni.macos-offload", category: "mount-agent")
    private var notified: Set<String> = []
    private var runtimes: [String: Set<String>] = [:]
    private var missing: [String: Set<String>] = [:]
    private var identity: String?
    private(set) var sleeping = false

    init(config: StorageConfig, actions: MountActions, flusher: MountFlusher) {
        self.config = config
        self.actions = actions
        self.flusher = flusher
    }

    func reconcile() throws {
        guard !sleeping else { return }
        try MountLifecycleFiles.withLock(config: config, fileManager: .default) {
            try MountOperation.requireClear(config)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else {
                return
            }
            if identity != saved.volumeUUID {
                runtimes.removeAll()
                missing.removeAll()
                notified.removeAll()
                identity = saved.volumeUUID
            }
            let mounts = try ManagedMounts.installed(config: config)
            let sets = mounts.filter(\.isDeviceSet)
            let before = try actions.state.mounts()
            do {
                _ = try actions.reconcileLocked(config: config, dryRun: false, createImages: false, selection: nil)
            } catch {
                notifyConflicts(mounts)
                throw error
            }
            notified.removeAll()
            guard !sets.isEmpty else { return }
            let current = try actions.resolvedConfig(config)
            let deviceSets = try ManagedMounts.installed(config: current).filter(\.isDeviceSet)
            for mount in deviceSets where before.entry(at: mount.mountPoint) == nil {
                // A fresh attach already refreshes CoreSimulator's view.
                forget(mount.id)
            }
            try checkRuntimes(deviceSets, current: current, saved: saved)
        }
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
                notifyConflicts(mounts)
                return
            }
            notified.removeAll()
            guard saved.volumeUUID == identity, mounts.contains(where: \.isDeviceSet) else { return }
            let current = try actions.resolvedConfig(config)
            let sets = try ManagedMounts.installed(config: current).filter(\.isDeviceSet)
            _ = try actions.verifiedMountedIDs(mounts: sets)
            try checkRuntimes(sets, current: current, saved: saved)
        }
    }

    static func repairCommand(_ config: StorageConfig) -> String {
        "macos-offload mounts repair --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) --scope user --backup-only"
    }

    private func notifyConflicts(_ mounts: [ManagedMount]) {
        guard let table = try? actions.state.mounts() else { return }
        let conflicts = Set(mounts.compactMap { mount -> String? in
            let path = mount.mountPoint
            guard table.entry(at: path) == nil, table.nested(under: path).isEmpty,
                  (try? StorageTransfer.checkPath(path, below: config.home)) != nil,
                  let entries = try? StorageTransfer.entries(path), !entries.isEmpty else { return nil }
            return mount.id
        })
        notified.formIntersection(conflicts)
        guard !conflicts.isSubset(of: notified) else { return }
        let message = "Local files in \(conflicts.sorted().joined(separator: ", ")). Reconnect and keep local files in a separate backup.\n" + Self.repairCommand(config)
        logger.error("\(message, privacy: .public)")
        // User paths are an argument, never interpolated into AppleScript source.
        let script = """
        on run argv
            display notification (item 1 of argv) with title "macos-offload needs repair"
        end run
        """
        do {
            let result = try actions.runner.run("/usr/bin/osascript", arguments: ["-e", script, "--", message],
                                                environment: [:], timeoutSeconds: 5)
            guard result.succeeded else { throw CommandError(result.stderr) }
            notified = conflicts
        } catch {
            logger.error("notification failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func sleep(deadline: ContinuousClock.Instant = .now + .seconds(15)) throws {
        sleeping = true
        guard .now < deadline else { return }
        try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 1) {
            try MountOperation.requireClear(config)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else { return }
            let current = try actions.resolvedConfig(config)
            let mounts = try ManagedMounts.installed(config: current)
            let table = try actions.state.mounts()
            let active = mounts.filter { table.entry(at: $0.mountPoint) != nil }
            guard !active.isEmpty else { return }
            _ = try actions.verifiedMountedIDs(mounts: active)
            guard .now < deadline else { return }
            let results = try flusher.flush(config: current)
            for mount in active {
                guard results.contains(where: { $0.path == mount.mountPoint && $0.error == nil }) else {
                    throw CommandError("sleep flush failed for \(mount.mountPoint)")
                }
            }
            guard results.contains(where: { $0.path == current.root && $0.error == nil }) else {
                throw CommandError("sleep flush failed for \(current.root)")
            }
            try actions.writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(state: .sleeping,
                rootPath: current.root, volumeUUID: saved.volumeUUID, mountedIDs: active.map(\.id)), config: config)
            for mount in active {
                guard .now < deadline else { break }
                do {
                    if mount.isDeviceSet { try EjectPreparation(runner: actions.runner).requireShutdown(at: mount.mountPoint) }
                    guard .now < deadline, try actions.state.mounts().nested(under: mount.mountPoint).isEmpty else { continue }
                    _ = try actions.unmount(managedMount: mount, dryRun: false, unlock: false)
                } catch {
                    logger.warning("sleep left \(mount.id, privacy: .public) mounted: \(String(describing: error), privacy: .public)")
                }
            }
            let remaining = try actions.state.mounts()
            let ids = active.filter { remaining.entry(at: $0.mountPoint) != nil }.map(\.id)
            try actions.writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(state: .sleeping,
                rootPath: current.root, volumeUUID: saved.volumeUUID, mountedIDs: ids), config: config)
        }
    }

    func wake() throws {
        sleeping = false
        try reconcile()
    }

    private func forget(_ id: String) {
        runtimes[id] = nil
        missing[id] = nil
    }

    private struct Listing: Decodable {
        struct Runtime: Decodable { let identifier: String; let isAvailable: Bool }
        let runtimes: [Runtime]
    }

    private func available(at path: String) throws -> Set<String> {
        let result = try actions.runner.run("/usr/bin/xcrun",
            arguments: ["simctl", "--set", path, "list", "runtimes", "-j"], environment: [:], timeoutSeconds: 10)
        guard result.succeeded else { throw CommandError(result.stderr) }
        let listing = try JSONDecoder().decode(Listing.self, from: Data(result.stdout.utf8))
        return Set(listing.runtimes.filter(\.isAvailable).map(\.identifier))
    }

    private func checkRuntimes(_ sets: [ManagedMount], current: StorageConfig, saved: MountConfiguration) throws {
        for mount in sets {
            let id = mount.id
            let path = mount.mountPoint
            guard FileManager.default.fileExists(atPath: path + "/device_set.plist") else { continue }
            // A failed listing is not evidence that a runtime disappeared.
            guard let live = try? available(at: path) else { continue }
            if let prior = runtimes[id] { missing[id, default: []].formUnion(prior.subtracting(live)) }
            runtimes[id] = live
            // Keep a return pending while the set is busy, but recheck that
            // the same runtime is still available before detaching anything.
            guard !missing[id, default: []].isDisjoint(with: live) else { continue }
            let prep = EjectPreparation(runner: actions.runner)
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
