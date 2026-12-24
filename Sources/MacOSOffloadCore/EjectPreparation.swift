import Darwin
import Foundation

struct EjectPreparation {
    let runner: CommandRunning
    var timeout: TimeInterval = 60

    struct Tool: Equatable {
        let uid: uid_t
        let pid: pid_t
        let path: String
    }

    private func checked(_ executable: String, _ arguments: [String]) throws -> String {
        let result = try runner.run(executable, arguments: arguments, environment: [:], timeoutSeconds: min(30, max(1, timeout)))
        guard result.succeeded else { throw CommandError("\(executable) failed: \(result.stderr)", exitCode: 69) }
        return result.stdout
    }

    func processes() throws -> [Tool] {
        let result = try checked("/bin/ps", ["-axww", "-o", "uid=,pid=,comm="])
        guard !result.isEmpty else { throw CommandError("empty process table") }
        return try result.split(separator: "\n").map { line in
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let uid = Int64(fields[0]), let pid = pid_t(fields[1]) else {
                throw CommandError("cannot parse process table")
            }
            return Tool(uid: uid_t(truncatingIfNeeded: uid), pid: pid, path: String(fields[2]).trimmingCharacters(in: .whitespaces))
        }
    }

    func stopTools(in root: String) throws {
        func tools() throws -> [Tool] {
            try processes().filter {
                $0.uid == getuid() && $0.pid > 1 && $0.pid != getpid() && PathMatching.isDescendant($0.path, of: root)
            }
        }
        for tool in try tools() {
            guard try tools().contains(tool) else { continue }
            _ = try checked("/bin/kill", ["-TERM", String(tool.pid)])
        }
        try waitUntil("tools on \(root) are still running") { try tools().isEmpty }
    }

    private struct Listing: Decodable {
        struct Device: Decodable { let udid: String; let state: String }
        let devices: [String: [Device]]
    }

    private func active(at path: String) throws -> [Listing.Device] {
        let output = try checked("/usr/bin/xcrun", ["simctl", "--set", path, "list", "devices", "-j"])
        return try JSONDecoder().decode(Listing.self, from: Data(output.utf8)).devices.values.flatMap { $0 }
            .filter { $0.state != "Shutdown" }
    }

    func requireShutdown(at path: String) throws {
        if try StorageTransfer.info(path + "/device_set.plist") != nil, try !active(at: path).isEmpty {
            throw CommandError("shut down active simulators in \(path) before moving data", exitCode: 75)
        }
    }

    func stopSimulators(at path: String) throws {
        let prefix = ["simctl", "--set", path]
        let devices = try active(at: path)
        guard !devices.isEmpty else { return }
        for device in devices where device.state != "Shutting Down" {
            _ = try checked("/usr/bin/xcrun", prefix + ["shutdown", device.udid])
        }
        try waitUntil("simulator shutdown timed out for \(path)") { try active(at: path).isEmpty }
    }

    private func waitUntil(_ message: String, _ condition: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while try !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CommandError(message, exitCode: 75) }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
}

extension MountActions {
    private struct ExternalVolume: Decodable {
        let Internal: Bool
        let VolumeUUID: String
        let MountPoint: String
        let DeviceNode: String
    }

    private func ejectTarget(_ config: StorageConfig, saved: MountConfiguration) throws -> ExternalVolume {
        let info = try runner.run("/usr/sbin/diskutil", arguments: ["info", "-plist", saved.volumeUUID], environment: [:])
        guard info.succeeded, let volume = try? PropertyListDecoder().decode(ExternalVolume.self, from: Data(info.stdout.utf8)),
              !volume.Internal, volume.VolumeUUID.caseInsensitiveCompare(saved.volumeUUID) == .orderedSame,
              volume.DeviceNode.hasPrefix("/dev/disk"), volume.MountPoint.hasPrefix("/"), volume.MountPoint != "/",
              PathMatching.same(config.root, volume.MountPoint) || PathMatching.isDescendant(config.root, of: volume.MountPoint),
              !PathMatching.isDescendant(config.home, of: volume.MountPoint), !PathMatching.same(config.home, volume.MountPoint),
              try detectVolume(of: config.root).uuid == saved.volumeUUID else {
            throw CommandError("refusing to eject an internal, unverified or home volume", exitCode: 78)
        }
        return volume
    }

    public func eject(config given: StorageConfig, dryRun: Bool) throws -> [String] {
        func work() throws -> [String] {
            try MountOperation.requireClear(given)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
                throw CommandError("nothing is installed", exitCode: 78)
            }
            let config = effectiveConfig(given)
            let volume = try ejectTarget(config, saved: saved)
            let installed = try ManagedMounts.installed(config: config)
            let table = try state.mounts()
            let mounts = installed.filter { table.entry(at: $0.mountPoint) != nil }
            _ = try verifiedMountedIDs(mounts: mounts)
            let sets = mounts.filter { ["devices", "test-devices"].contains($0.id) }
            var plans = sets.map { "Shut down simulators in \($0.mountPoint) and wait for shutdown" }
            plans += ["Stop tools running from \(volume.MountPoint)", "Flush and detach managed images", "Eject \(volume.DeviceNode)"]
            if dryRun { return plans }
            let prep = EjectPreparation(runner: runner)
            for mount in sets where fileManager.fileExists(atPath: mount.mountPoint + "/device_set.plist") {
                try prep.stopSimulators(at: mount.mountPoint)
            }
            try prep.stopTools(in: volume.MountPoint)
            let current = try state.mounts()
            guard mounts.allSatisfy({ current.nested(under: $0.mountPoint).isEmpty }) else {
                throw CommandError("nested mounts are still active", exitCode: 75)
            }
            _ = try verifiedMountedIDs(mounts: mounts)
            for mount in mounts {
                try SystemVolumeSyncer().sync(mountPoint: mount.mountPoint)
                _ = try unmount(managedMount: mount, dryRun: false, unlock: false)
            }
            let remaining = try state.attachments()
            guard installed.allSatisfy({ remaining.attachments(of: $0.imagePath).isEmpty }),
                  try ejectTarget(config, saved: saved).DeviceNode == volume.DeviceNode else {
                throw CommandError("volume changed or image still attached", exitCode: 75)
            }
            try SystemVolumeSyncer().sync(mountPoint: config.root)
            try runOrThrow(["/usr/sbin/diskutil", "eject", volume.DeviceNode])
            try writeLifecycleSnapshot(snapshot: MountLifecycleSnapshot(state: .waitingForVolume,
                rootPath: config.root, volumeUUID: saved.volumeUUID, mountedIDs: []), config: config)
            return plans
        }
        return try dryRun ? work() : MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
    }
}
