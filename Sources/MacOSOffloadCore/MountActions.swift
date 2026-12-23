import Darwin
import Foundation

public struct MountStatusReport: Codable, Equatable, Sendable {
    public let checks: [DoctorCheck]
    public let lifecycle: MountLifecycleSnapshot?

    public var passed: Bool {
        checks.allSatisfy { $0.status != .fail }
            && lifecycle.map { $0.state == .ready } != false
    }

    public var failureCount: Int {
        checks.filter { $0.status == .fail }.count
            + (lifecycle.map { $0.state == .ready ? 0 : 1 } ?? 0)
    }

    public init(checks: [DoctorCheck], lifecycle: MountLifecycleSnapshot? = nil) {
        self.checks = checks
        self.lifecycle = lifecycle
    }
}

public struct MountActions {
    /// Mode of a mount folder while nothing is mounted on it. Read-only, so that tools fail
    /// cleanly when the disk is unplugged, not fill the internal disk with stray data.
    static let lockedMode = 0o555

    private let runner: CommandRunning
    private let fileManager: FileManager
    private let state: MountStateReading
    private let images: DiskImageTool
    private let reserve: SpaceReserve
    private let probe: MountProbing

    public init(
        runner: CommandRunning = SystemCommandRunner(),
        fileManager: FileManager = .default,
        state: MountStateReading? = nil,
        reserve: SpaceReserve = SpaceReserve(),
        probe: MountProbing? = nil
    ) {
        self.probe = probe ?? MountProbeFactory.matching(runner)
        self.runner = runner
        self.fileManager = fileManager
        self.state = state ?? MountStateFactory.matching(runner)
        self.images = DiskImageTool(runner: runner)
        self.reserve = reserve
    }

    public func install(config: StorageConfig, toolPath: String, scope: LaunchdScope, load: Bool, dryRun: Bool) throws -> [String] {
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
        try preflight(scope: scope, dryRun: dryRun)
        var actions: [String] = []
        actions.append(contentsOf: try reconcile(config: config, dryRun: dryRun, createImages: true))
        actions.append(contentsOf: try installLaunchd(config: config, toolPath: toolPath, scope: scope, load: load, dryRun: dryRun))
        return actions
    }

    public func repair(config: StorageConfig, toolPath: String, scope: LaunchdScope, load: Bool, dryRun: Bool) throws -> [String] {
        try install(config: config, toolPath: toolPath, scope: scope, load: load, dryRun: dryRun)
    }

    public func reconcile(
        config: StorageConfig,
        dryRun: Bool,
        createImages: Bool = false
    ) throws -> [String] {
        if dryRun {
            var actions = try reconcileUnlocked(
                config: config,
                dryRun: true,
                createImages: createImages
            )
            if createImages {
                actions.append(contentsOf: try reserve.ensure(config: config, dryRun: true, fileManager: fileManager))
            }
            return actions
        }

        return try MountLifecycleFiles.withLock(config: config, fileManager: fileManager) {
            do {
                let volume = try resolveVolume(config: config)
                try writeLifecycleSnapshot(
                    snapshot: MountLifecycleSnapshot(
                        state: .reconciling,
                        rootPath: volume.config.root,
                        volumeUUID: volume.uuid,
                        mountedIDs: []
                    ),
                    config: config
                )
                var actions = volume.notes
                actions.append(
                    contentsOf: try reconcileUnlocked(
                        config: volume.config,
                        dryRun: false,
                        createImages: createImages
                    )
                )
                let mountedIDs = try verifiedMountedIDs(config: volume.config)
                if createImages {
                    // The reserve is a convenience. It must never fail an install whose
                    // images are already mounted.
                    do {
                        actions.append(contentsOf: try reserve.ensure(config: volume.config, dryRun: false, fileManager: fileManager))
                    } catch {
                        actions.append("skipped the free-space reserve: \(describe(error))")
                    }
                }
                try writeLifecycleSnapshot(
                    snapshot: MountLifecycleSnapshot(
                        state: .ready,
                        rootPath: volume.config.root,
                        volumeUUID: volume.uuid,
                        mountedIDs: mountedIDs
                    ),
                    config: config
                )
                return actions
            } catch {
                var message = (error as? CommandError)?.message ?? error.localizedDescription
                let state: MountLifecycleState
                if message.hasPrefix(Self.rootUnavailable) {
                    state = .waitingForVolume
                    // The disk is gone. Images that are still attached are dead weight: an idle
                    // mount can stay listed, accept writes that are lost, and block the next
                    // attach. Release the dead ones so the locked folders show through.
                    do {
                        let effective = effectiveConfig(config)
                        _ = try releaseOrphanedAttachments(config: effective, dryRun: false)
                        try lockEmptyBareMountFolders(config: effective)
                    } catch {
                        message += "; " + ((error as? CommandError)?.message ?? error.localizedDescription)
                    }
                } else if message.contains("UUID") {
                    state = .blockedWrongVolume
                } else if message.contains("different backend") {
                    state = .blockedWrongBackend
                } else {
                    state = .failed
                }
                try? writeLifecycleSnapshot(
                    snapshot: MountLifecycleSnapshot(
                        state: state,
                        rootPath: config.root,
                        volumeUUID: nil,
                        mountedIDs: [],
                        lastError: message
                    ),
                    config: config
                )
                throw error
            }
        }
    }

    static let rootUnavailable = "configured external root is not available"

    /// The configuration with the root where the volume is mounted right now. The volume is
    /// found by its UUID, so a volume that came back as "/Volumes/Name 1" is still found.
    /// Returns the given configuration when there is no saved identity, when the given root is
    /// not the saved one, or when the volume is absent. Checks nothing: see `resolvedConfig`.
    public func effectiveConfig(_ config: StorageConfig) -> StorageConfig {
        guard let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
              PathMatching.same(saved.rootPath, config.root),
              let root = try? relocatedRoot(saved: saved),
              fileManager.fileExists(atPath: root) else {
            return config
        }
        return config.replacingRoot(root)
    }

    /// Like `effectiveConfig`, but with every identity check of a reconcile: the root must be
    /// the saved one and must sit on the volume with the saved UUID. Without a saved identity
    /// the given configuration is returned as it is. Writes nothing.
    public func resolvedConfig(_ config: StorageConfig) throws -> StorageConfig {
        guard try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) != nil else {
            return config
        }
        return try resolveVolume(config: config).config
    }

    /// Releases what an unplugged disk leaves behind, and nothing else.
    ///
    /// Only attachments whose image file is gone are looked at. That alone proves nothing (a
    /// volume renamed while mounted looks the same), so:
    /// - mounted on a managed folder: force-ejected only when the probe proves the mount dead;
    /// - one of this install's images, attached but not mounted: ejected without force;
    /// - anything else, including an image mounted somewhere unrelated: left alone.
    public func releaseOrphanedAttachments(config: StorageConfig, dryRun: Bool) throws -> [String] {
        var actions: [String] = []
        let managedMounts = ManagedMounts.user(config: config)
        for attachment in try state.attachments() where isGone(attachment.imagePath) {
            let managedMountPoints = attachment.mountPoints.filter { mountPoint in
                managedMounts.contains { PathMatching.same($0.mountPoint, mountPoint) }
            }
            if !managedMountPoints.isEmpty {
                if dryRun {
                    actions.append("release \(managedMountPoints.joined(separator: ", ")) if it no longer answers")
                } else if managedMountPoints.allSatisfy({ probe.isDead(mountPoint: $0) }) {
                    actions.append(contentsOf: try eject(attachment, force: true, dryRun: false))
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
        for managedMount in ManagedMounts.user(config: config) {
            var isDirectory: ObjCBool = false
            guard mounts.entry(at: managedMount.mountPoint) == nil,
                  !isSymlink(managedMount.mountPoint),
                  fileManager.fileExists(atPath: managedMount.mountPoint, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  (try? fileManager.contentsOfDirectory(atPath: managedMount.mountPoint))?.isEmpty == true else {
                continue
            }
            try fileManager.setAttributes([.posixPermissions: Self.lockedMode], ofItemAtPath: managedMount.mountPoint)
        }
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
        var actions: [String] = []
        let config = dryRun ? config : effectiveConfig(config)

        if scope == .user || scope == .all {
            if unload {
                let uid = getuid()
                actions.append("launchctl bootout gui/\(uid) \(config.mountUserLaunchAgentPath.shellQuoted) || true")
                if !dryRun {
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "gui/\(uid)", config.mountUserLaunchAgentPath], environment: [:])
                }
            }
            actions.append("rm -f \(config.mountUserLaunchAgentPath.shellQuoted)")
            if !dryRun {
                try? fileManager.removeItem(atPath: config.mountUserLaunchAgentPath)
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
                try? fileManager.removeItem(atPath: config.mountSystemLaunchDaemonPath)
                try? fileManager.removeItem(atPath: config.mountSystemHelperPath)
                try? fileManager.removeItem(atPath: config.systemLaunchDaemonPath)
                try? fileManager.removeItem(atPath: config.cacheHelperPath)
            }
        }

        if scope == .user || scope == .all {
            // One busy mount must not leave the other folders locked with no agent to mount them.
            var firstFailure: Error?
            for managedMount in ManagedMounts.user(config: config) {
                do {
                    actions.append(contentsOf: try unmount(managedMount: managedMount, dryRun: dryRun))
                } catch {
                    firstFailure = firstFailure ?? error
                }
            }
            if let firstFailure {
                throw firstFailure
            }
        }

        return actions
    }

    public func status(config: StorageConfig, scope: LaunchdScope) -> MountStatusReport {
        MountStatusReport(
            checks: mountChecks(config: effectiveConfig(config), scope: scope, includeLaunchd: true),
            lifecycle: MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)
        )
    }

    public func mountChecks(config: StorageConfig, scope: LaunchdScope, includeLaunchd: Bool) -> [DoctorCheck] {
        var checks: [DoctorCheck] = []
        let mounts = ManagedMounts.matching(scope: scope, config: config)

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

        for managedMount in mounts {
            checks.append(symlinkCheck(managedMount))
            checks.append(imageCheck(managedMount))
            guard let mountEntries, let attachments else {
                continue
            }
            checks.append(mountCheck(managedMount, mounts: mountEntries))
            checks.append(apfsCheck(managedMount))
            checks.append(ownersCheck(managedMount))
            checks.append(backendCheck(managedMount, attachments: attachments))
        }

        if scope == .user || scope == .all, !mounts.isEmpty {
            checks.append(reserve.check(config: config, fileManager: fileManager))
        }

        if includeLaunchd {
            if scope == .user || scope == .all {
                checks.append(pathExists(config.mountUserLaunchAgentPath, label: "Mount user LaunchAgent exists"))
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
        for managedMount in mounts {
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
                    try images.create(
                        imagePath: managedMount.imagePath,
                        size: managedMount.defaultSize,
                        volumeName: managedMount.volumeName,
                        fileManager: fileManager
                    )
                }
            }
        }
        return actions
    }

    private func reconcileUnlocked(
        config: StorageConfig,
        dryRun: Bool,
        createImages: Bool
    ) throws -> [String] {
        let mounts = ManagedMounts.user(config: config)
        var actions: [String] = []
        if createImages {
            actions.append(contentsOf: try createSparsebundles(mounts: mounts, dryRun: dryRun))
        } else {
            for managedMount in mounts where !fileManager.fileExists(atPath: managedMount.imagePath) {
                throw CommandError("missing sparsebundle: \(managedMount.imagePath)", exitCode: 78)
            }
        }
        actions.append(
            contentsOf: try mount(
                mounts: mounts,
                config: config,
                allowBackup: createImages,
                dryRun: dryRun
            )
        )
        return actions
    }

    private struct ResolvedVolume {
        let uuid: String
        let config: StorageConfig
        let notes: [String]
    }

    private struct DetectedVolume {
        let uuid: String
        let relativePath: String?
    }

    /// Checks that the root is on the volume this install belongs to, and finds that volume by
    /// UUID when it is mounted somewhere else than last time.
    private func resolveVolume(config: StorageConfig) throws -> ResolvedVolume {
        guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) else {
            guard fileManager.fileExists(atPath: config.root) else {
                throw CommandError("\(Self.rootUnavailable): \(config.root)", exitCode: 69)
            }
            let detected = try detectVolume(of: config.root)
            try MountLifecycleFiles.write(
                configuration: MountConfiguration(
                    rootPath: config.root,
                    volumeUUID: detected.uuid,
                    volumeRelativePath: detected.relativePath
                ),
                config: config,
                fileManager: fileManager
            )
            return ResolvedVolume(uuid: detected.uuid, config: config, notes: [])
        }

        guard saved.schemaVersion == 1 else {
            throw CommandError(
                "unsupported mount configuration schema version: \(saved.schemaVersion)",
                exitCode: 78
            )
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
            return ResolvedVolume(uuid: saved.volumeUUID, config: config.replacingRoot(root), notes: notes)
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
        guard detected.uuid == saved.volumeUUID else {
            throw CommandError(
                "external volume UUID mismatch at \(config.root): expected \(saved.volumeUUID), found \(detected.uuid). "
                    + "The expected volume is not attached, and this folder is on another volume.",
                exitCode: 78
            )
        }
        if saved.volumeRelativePath == nil, let relativePath = detected.relativePath {
            // Written by 0.3.3 or earlier: add what is needed to find the volume by UUID later.
            try MountLifecycleFiles.write(
                configuration: MountConfiguration(
                    rootPath: saved.rootPath,
                    volumeUUID: saved.volumeUUID,
                    volumeRelativePath: relativePath
                ),
                config: config,
                fileManager: fileManager
            )
        }
        return ResolvedVolume(uuid: detected.uuid, config: config, notes: [])
    }

    /// Where the saved root is right now, when its volume can be found by UUID. Nil when the
    /// identity cannot be used for a lookup or the volume is not mounted.
    private func relocatedRoot(saved: MountConfiguration) throws -> String? {
        guard !saved.volumeUUID.hasPrefix("local:"),
              let relative = saved.volumeRelativePath ?? Self.relativePath(belowVolumes: saved.rootPath) else {
            return nil
        }
        let result = try runner.run(
            "/usr/sbin/diskutil",
            arguments: ["info", saved.volumeUUID],
            environment: [:],
            timeoutSeconds: 30
        )
        guard result.succeeded,
              TextParsers.volumeUUID(fromDiskutilInfo: result.stdout)?.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame,
              let mountPoint = TextParsers.volumeMountPoint(fromDiskutilInfo: result.stdout),
              mountPoint.hasPrefix("/") else {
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
    private func detectVolume(of path: String) throws -> DetectedVolume {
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

        let result = try runner.run(
            "/usr/sbin/diskutil",
            arguments: ["info", device],
            environment: [:],
            timeoutSeconds: 30
        )
        let detectedUUID = result.succeeded ? TextParsers.volumeUUID(fromDiskutilInfo: result.stdout) : nil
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

    private func verifiedMountedIDs(config: StorageConfig) throws -> [String] {
        let mounts = try state.mounts()
        let attachments = try state.attachments()

        var mountedIDs: [String] = []
        for managedMount in ManagedMounts.user(config: config) {
            guard mounts.entry(at: managedMount.mountPoint) != nil else {
                throw CommandError("mount did not appear after reconciliation: \(managedMount.mountPoint)", exitCode: 69)
            }
            guard attachments.contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint) else {
                throw CommandError(
                    "mountpoint is mounted from a different backend: \(managedMount.mountPoint)",
                    exitCode: 78
                )
            }
            mountedIDs.append(managedMount.id)
        }
        return mountedIDs
    }

    private func writeLifecycleSnapshot(
        snapshot: MountLifecycleSnapshot,
        config: StorageConfig
    ) throws {
        if let previous = MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager),
           previous.state == snapshot.state,
           previous.rootPath == snapshot.rootPath,
           previous.volumeUUID == snapshot.volumeUUID,
           previous.mountedIDs == snapshot.mountedIDs,
           previous.lastError == snapshot.lastError {
            return
        }
        try MountLifecycleFiles.write(
            snapshot: snapshot,
            config: config,
            fileManager: fileManager
        )
    }

    private func mount(
        mounts: [ManagedMount],
        config: StorageConfig,
        allowBackup: Bool,
        dryRun: Bool
    ) throws -> [String] {
        var actions: [String] = []
        for managedMount in mounts {
            actions.append(
                contentsOf: try mount(
                    managedMount: managedMount,
                    backupRoot: backupRoot(for: managedMount, config: config),
                    allowBackup: allowBackup,
                    dryRun: dryRun
                )
            )
        }
        return actions
    }

    private func mount(
        managedMount: ManagedMount,
        backupRoot: String,
        allowBackup: Bool,
        dryRun: Bool
    ) throws -> [String] {
        try rejectSymlink(managedMount.mountPoint)

        let mounts = try state.mounts()
        let attachments = try state.attachments()

        var actions: [String] = []
        if mounts.entry(at: managedMount.mountPoint) != nil {
            let occupants = attachments.filter { attachment in
                attachment.mountPoints.contains { PathMatching.same($0, managedMount.mountPoint) }
            }
            let isConfiguredImage = attachments.contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint)
            // Force is only for a mount that is proven dead: what a pulled disk leaves behind.
            // A dry run changes nothing, so it does not probe either.
            let isDead = !dryRun
                && !occupants.isEmpty
                && (isConfiguredImage || occupants.allSatisfy { isGone($0.imagePath) })
                && probe.isDead(mountPoint: managedMount.mountPoint)
            if !isDead {
                if isConfiguredImage {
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
            for occupant in occupants {
                actions.append(contentsOf: try eject(occupant, force: true, dryRun: false))
            }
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
                backupRoot: backupRoot,
                allowBackup: allowBackup,
                dryRun: dryRun
            )
        )
        let command = images.attachCommand(imagePath: managedMount.imagePath, mountPoint: managedMount.mountPoint)
        actions.append(command.map(\.shellQuoted).joined(separator: " "))
        if !dryRun {
            try runOrThrow(command)
        }
        return actions
    }

    /// An image that is attached but not mounted where it belongs blocks the next attach.
    /// It is ejected without force: a leftover of an unplug goes away like that (seen on a
    /// disposable image), and an image that someone is repairing or has open somewhere else
    /// makes this fail instead of being cut off.
    private func releaseStaleAttachments(
        for managedMount: ManagedMount,
        attachments: [DiskImageAttachment],
        dryRun: Bool
    ) throws -> [String] {
        var actions: [String] = []
        for attachment in attachments.attachments(of: managedMount.imagePath)
        where !attachment.mountPoints.contains(where: { PathMatching.same($0, managedMount.mountPoint) }) {
            actions.append(contentsOf: try eject(attachment, force: false, dryRun: dryRun))
        }
        return actions
    }

    /// The root that a managed image lives under: its path minus the fixed part below "Xcode".
    private func root(of managedMount: ManagedMount) -> String {
        guard let range = managedMount.imagePath.range(of: "/Xcode/", options: .backwards) else {
            return managedMount.imagePath
        }
        return String(managedMount.imagePath[..<range.lowerBound])
    }

    private func eject(_ attachment: DiskImageAttachment, force: Bool, dryRun: Bool) throws -> [String] {
        guard let device = attachment.wholeDisk ?? attachment.devices.first else {
            throw CommandError("attached image has no device to eject: \(attachment.imagePath)", exitCode: 70)
        }
        let command = images.ejectCommand(target: device, force: force)
        if !dryRun {
            do {
                try runOrThrow(command)
            } catch {
                // A dead attachment can vanish by itself between the listing and the eject.
                let stillAttached = try state.attachments().contains { $0.devices.contains(device) }
                if stillAttached {
                    let location = attachment.mountPoints.isEmpty ? "" : " (mounted at \(attachment.mountPoints.joined(separator: ", ")))"
                    throw CommandError(
                        "cannot release \(attachment.imagePath)\(location): \(describe(error))",
                        exitCode: (error as? CommandError)?.exitCode ?? 70
                    )
                }
            }
        }
        return [command.map(\.shellQuoted).joined(separator: " ")]
    }

    private func unmount(managedMount: ManagedMount, dryRun: Bool) throws -> [String] {
        let mounts = try state.mounts()
        guard mounts.entry(at: managedMount.mountPoint) != nil else {
            return ["not mounted \(managedMount.mountPoint.shellQuoted)"] + (try unlockMountpoint(managedMount, dryRun: dryRun))
        }

        guard try state.attachments().contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint) else {
            throw CommandError("refusing to detach mountpoint from a different backend: \(managedMount.mountPoint)", exitCode: 78)
        }

        let command = images.ejectCommand(target: managedMount.mountPoint, force: false)
        if !dryRun {
            try runOrThrow(command)
        }
        return [command.map(\.shellQuoted).joined(separator: " ")] + (try unlockMountpoint(managedMount, dryRun: dryRun))
    }

    /// After uninstall the folder is an ordinary folder on the internal disk again.
    private func unlockMountpoint(_ managedMount: ManagedMount, dryRun: Bool) throws -> [String] {
        guard fileManager.fileExists(atPath: managedMount.mountPoint), !isSymlink(managedMount.mountPoint) else {
            return []
        }
        if !dryRun {
            // Only a bare folder: never change the root of a volume that is still mounted here.
            guard try state.mounts().entry(at: managedMount.mountPoint) == nil else {
                return []
            }
            let mode = Int(managedMount.requiredMode, radix: 8) ?? 0o755
            try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: managedMount.mountPoint)
        }
        return ["chmod \(managedMount.requiredMode) \(managedMount.mountPoint.shellQuoted)"]
    }

    private func prepareMountpoint(
        _ managedMount: ManagedMount,
        backupRoot: String,
        allowBackup: Bool,
        dryRun: Bool
    ) throws -> [String] {
        let parent = URL(fileURLWithPath: managedMount.mountPoint).deletingLastPathComponent().path
        var actions = ["mkdir -p \(parent.shellQuoted)"]
        if !dryRun {
            try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }

        if fileManager.fileExists(atPath: managedMount.mountPoint) {
            // An unreadable folder is not an empty folder.
            let contents = try fileManager.contentsOfDirectory(atPath: managedMount.mountPoint)
            if !contents.isEmpty {
                guard allowBackup else {
                    throw CommandError(
                        "refusing runtime reconciliation because mountpoint contains data: \(managedMount.mountPoint)",
                        exitCode: 78
                    )
                }
                let backupDirectory = "\(backupRoot)/\(timestamp())/\(managedMount.id)"
                let manifest = "\(backupDirectory).manifest"
                actions.append("mkdir -p \(URL(fileURLWithPath: backupDirectory).deletingLastPathComponent().path.shellQuoted)")
                actions.append("write \(manifest.shellQuoted)")
                actions.append("mv \(managedMount.mountPoint.shellQuoted) \(backupDirectory.shellQuoted)")
                if !dryRun {
                    try fileManager.createDirectory(
                        atPath: URL(fileURLWithPath: backupDirectory).deletingLastPathComponent().path,
                        withIntermediateDirectories: true
                    )
                    let body = "id=\(managedMount.id)\nmountPoint=\(managedMount.mountPoint)\nbackup=\(backupDirectory)\n"
                    try body.write(toFile: manifest, atomically: true, encoding: .utf8)
                    try fileManager.moveItem(atPath: managedMount.mountPoint, toPath: backupDirectory)
                }
            }
        }

        let lockedMode = String(Self.lockedMode, radix: 8)
        actions.append("mkdir -p \(managedMount.mountPoint.shellQuoted)")
        actions.append("chmod 0\(lockedMode) \(managedMount.mountPoint.shellQuoted)")

        if !dryRun {
            try fileManager.createDirectory(atPath: managedMount.mountPoint, withIntermediateDirectories: true)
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
                let uid = getuid()
                actions.append("launchctl bootout gui/\(uid) \(config.mountUserLaunchAgentPath.shellQuoted) || true")
                actions.append("launchctl bootstrap gui/\(uid) \(config.mountUserLaunchAgentPath.shellQuoted)")
                if !dryRun {
                    _ = try? runner.run("/bin/launchctl", arguments: ["bootout", "gui/\(uid)", config.mountUserLaunchAgentPath], environment: [:])
                    try runOrThrow(["/bin/launchctl", "bootstrap", "gui/\(uid)", config.mountUserLaunchAgentPath])
                }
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

    private func apfsCheck(_ managedMount: ManagedMount) -> DoctorCheck {
        let result = try? runner.run("/usr/sbin/diskutil", arguments: ["info", managedMount.mountPoint], environment: [:])
        guard let result, result.succeeded, TextParsers.isAPFS(fromDiskutilInfo: result.stdout) else {
            return DoctorCheck(.fail, "Mount \(managedMount.id) filesystem is APFS", detail: managedMount.mountPoint)
        }
        return DoctorCheck(.pass, "Mount \(managedMount.id) filesystem is APFS")
    }

    private func ownersCheck(_ managedMount: ManagedMount) -> DoctorCheck {
        let result = try? runner.run("/usr/sbin/diskutil", arguments: ["info", managedMount.mountPoint], environment: [:])
        guard let result, result.succeeded else {
            return DoctorCheck(.fail, "Mount \(managedMount.id) owners are enabled", detail: managedMount.mountPoint)
        }
        if TextParsers.ownersEnabled(fromDiskutilInfo: result.stdout) == true {
            return DoctorCheck(.pass, "Mount \(managedMount.id) owners are enabled")
        }
        return DoctorCheck(.fail, "Mount \(managedMount.id) owners are enabled", detail: managedMount.mountPoint)
    }

    private func backendCheck(_ managedMount: ManagedMount, attachments: [DiskImageAttachment]) -> DoctorCheck {
        if attachments.contains(imagePath: managedMount.imagePath, mountedAt: managedMount.mountPoint) {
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
        guard let result = try? runner.run("/usr/sbin/diskutil", arguments: ["info", mountPoint], environment: [:]),
              result.succeeded,
              TextParsers.isAPFS(fromDiskutilInfo: result.stdout) else {
            return false
        }

        let diskProtocol = TextParsers.diskProtocol(fromDiskutilInfo: result.stdout) ?? ""
        let deviceLocation = TextParsers.deviceLocation(fromDiskutilInfo: result.stdout) ?? ""

        if diskProtocol.localizedCaseInsensitiveContains("Disk Image") {
            return false
        }

        let physicalExternalProtocols = ["USB", "Thunderbolt", "FireWire"]
        if physicalExternalProtocols.contains(where: { diskProtocol.localizedCaseInsensitiveContains($0) }) {
            return true
        }

        return !diskProtocol.isEmpty && deviceLocation.localizedCaseInsensitiveContains("External")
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

    private func rejectSymlink(_ path: String) throws {
        if isSymlink(path) {
            throw CommandError("mountpoint must not be a symlink: \(path)", exitCode: 78)
        }
    }

    private func backupRoot(for managedMount: ManagedMount, config: StorageConfig) -> String {
        switch managedMount.scope {
        case .user:
            config.mountUserBackupRoot
        case .system:
            config.mountSystemBackupRoot
        }
    }

    private func isSymlink(_ path: String) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: path)) != nil
    }

    private func preflight(scope: LaunchdScope, dryRun: Bool) throws {
        guard !dryRun, scope == .system else {
            return
        }
        guard geteuid() == 0 else {
            throw CommandError("system mount scope requires root. Re-run with sudo or use --scope user.", exitCode: 77)
        }
    }

    private func runOrThrow(_ command: [String]) throws {
        guard let executable = command.first else {
            throw CommandError("empty command")
        }
        let result = try runner.run(executable, arguments: Array(command.dropFirst()), environment: [:])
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

    private func describe(_ error: Error) -> String {
        (error as? CommandError)?.message ?? error.localizedDescription
    }

    private func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
