import Darwin
import Foundation

struct EjectPreparation {
    let runner: CommandRunning
    var timeout: TimeInterval = 60
    var profiles: [String] = []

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

    /// Process names identify sessions that can close and reopen files between
    /// operations. The ordinary (non-forced) eject still checks for other users.
    func busyComponents() throws -> [String: String] {
        var busy: [String: String] = [:]
        for tool in try processes() where tool.uid == getuid() {
            let ids: [String]
            switch (tool.path as NSString).lastPathComponent {
            case "xcodebuild", "swift-build", "swift-frontend":
                ids = ["archives", "derived-data", "previews", "test-devices"]
            case "swift-test", "xctest":
                ids = ["derived-data", "test-devices", "devices"]
            case "devicectl", "ios-deploy":
                ids = ["device-support"]
            case "XCPreviewAgent", "XCPreviewAgentRunner":
                ids = ["previews"]
            case "Xcode":
                ids = ["derived-data", "archives", "previews", "device-support"]
            default: continue
            }
            for id in ids { busy[id] = "\(tool.path) (PID \(tool.pid))" }
        }
        if let app = busy["derived-data"] ?? busy["previews"] ?? busy["device-support"] {
            busy["xcode-apps"] = app
        }
        return busy
    }

    /// Programs that write to these folders at any moment, so a copy would not be complete.
    func requireIdleTools(_ ids: [String], home: String) throws {
        let programs: [String: Set<String>] = [
            "rustup": ["rustup", "rustc", "cargo", "rust-analyzer"], "uv-python": ["uv", "uvx"], "ollama": ["ollama", "Ollama"],
            "android-sdk": ["adb", "studio"], "android-avd": ["studio"],
            "jetbrains": ["idea", "pycharm", "webstorm", "phpstorm", "goland", "rubymine", "clion", "rider", "datagrip",
                          "dataspell", "rustrover", "aqua", "gateway", "fleet"]
        ]
        let mounts = Components.mounts(ids: ids, config: StorageConfig(root: "/", home: home)).filter { $0.imagePath.contains("/Tools/") }
        guard !mounts.isEmpty else { return }
        try requireStoppedVMs(mounts.map(\.id))
        for tool in try processes() where tool.uid == getuid() {
            let name = (tool.path as NSString).lastPathComponent
            guard mounts.contains(where: { programs[$0.id]?.contains(name) == true || tool.path.hasPrefix($0.mountPoint + "/") }) else { continue }
            throw CommandError("quit \(tool.path) (PID \(tool.pid)) before moving its files", exitCode: 75)
        }
    }

    /// A program of this user with the folder in its arguments, or one of these tools.
    func user(of folder: String, tools: [String]) throws -> String? {
        let result = try checked("/bin/ps", ["-axww", "-o", "uid=,pid=,args="])
        for line in result.split(separator: "\n") {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, fields[0] == String(getuid()), fields[1] != String(getpid()) else { continue }
            // A tool can be a script, so its name can come after the name of the interpreter.
            let names = fields[2].split(separator: " ").prefix(3).map { ($0 as NSString).lastPathComponent }
            guard fields[2].contains(folder + "/") || names.contains(where: tools.contains) else { continue }
            // Only the name. Arguments can hold passwords.
            return "\(names.first(where: tools.contains) ?? names.first ?? "a program") (PID \(fields[1]))"
        }
        return nil
    }

    func requireStoppedVMs(_ ids: [String]) throws {
        let vms = Set(ids).intersection(["docker","orbstack","colima","android-avd"])
        guard !vms.isEmpty else { return }
        for tool in try processes() {
            let name = (tool.path as NSString).lastPathComponent.lowercased()
            let active = (vms.contains("docker") && (name.hasPrefix("com.docker.") || name == "docker desktop"))
                || (vms.contains("orbstack") && (name.hasPrefix("orbstack") || name == "vmgr" || name == "orbdaemon"))
                || (vms.contains("colima") && ["limactl","lima","colima","lima-hostagent"].contains(name))
                || (vms.contains("android-avd") && name == "emulator")
                || name.hasPrefix("qemu-system-")
            if active { throw CommandError("stop \(tool.path) (PID \(tool.pid)) before moving or ejecting VM storage", exitCode: 75) }
        }
    }

    func requireIdleSessions() throws {
        if let tool = try busyComponents().values.sorted().first {
            throw CommandError("wait for \(tool) to finish or close it before ejecting for sleep", exitCode: 75)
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
        let output = try checked("/usr/bin/xcrun", ["simctl"] + profiles + ["--set", path, "list", "devices", "-j"])
        return try JSONDecoder().decode(Listing.self, from: Data(output.utf8)).devices.values.flatMap { $0 }
            .filter { $0.state != "Shutdown" }
    }

    func requireShutdown(at path: String) throws {
        if try StorageTransfer.info(path + "/device_set.plist") != nil, try !active(at: path).isEmpty {
            throw CommandError("shut down active simulators in \(path) before moving data", exitCode: 75)
        }
    }

    func stopSimulators(at path: String) throws {
        let prefix = ["simctl"] + profiles + ["--set", path]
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
        struct Store: Decodable { let APFSPhysicalStore: String }
        let APFSPhysicalStores: [Store]?

        func devicesToConfirm() throws -> Set<String> {
            guard let stores = APFSPhysicalStores, !stores.isEmpty else {
                throw CommandError("cannot identify the APFS backing store for \(DeviceNode)", exitCode: 78)
            }
            var devices: Set<String> = [String(DeviceNode.dropFirst("/dev/".count))]
            for store in stores {
                let id = store.APFSPhysicalStore
                let number = id.dropFirst(4).prefix(while: \.isNumber)
                guard id.hasPrefix("disk"), !number.isEmpty else {
                    throw CommandError("invalid APFS backing store \(id)", exitCode: 78)
                }
                devices.insert(id)
                devices.insert("disk" + number)
            }
            return devices
        }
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

    private func confirmEjection(_ volume: ExternalVolume) throws {
        struct Inventory: Decodable { let AllDisks: [String] }
        let result = try runner.run("/usr/sbin/diskutil", arguments: ["list", "-plist"],
                                    environment: [:], timeoutSeconds: 10)
        guard result.succeeded,
              let disks = try? PropertyListDecoder().decode(Inventory.self, from: Data(result.stdout.utf8)).AllDisks,
              !disks.isEmpty, try volume.devicesToConfirm().isDisjoint(with: disks),
              try !state.mounts().contains(where: {
                  $0.device == volume.DeviceNode || PathMatching.same($0.mountPoint, volume.MountPoint)
              }) else {
            throw CommandError("cannot confirm ejection of \(volume.DeviceNode), sleep was not requested", exitCode: 75)
        }
    }

    public func eject(config given: StorageConfig, dryRun: Bool, sleep: Bool = false) throws -> [String] {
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
            if sleep {
                _ = try volume.devicesToConfirm()
                plans.insert("Check for active Xcode sessions, builds and tests", at: 0)
                plans.append("Confirm ejection and request system sleep")
            }
            if dryRun { return plans }
            let prep = EjectPreparation(runner: runner, profiles: installed.profileArguments(config))
            try prep.requireStoppedVMs(saved.components ?? [])
            if sleep { try prep.requireIdleSessions() }
            for mount in sets where fileManager.fileExists(atPath: mount.mountPoint + "/device_set.plist") {
                try prep.stopSimulators(at: mount.mountPoint)
            }
            if sleep { try prep.requireIdleSessions() }
            if mounts.contains(where: \.isRuntime) {
                for set in Components.mounts(ids: ["devices", "test-devices"], config: config) where !sets.contains(set) {
                    try StorageTransfer.checkPath(set.mountPoint, below: config.home)
                    try prep.requireShutdown(at: set.mountPoint)
                }
            }
            for app in mounts where app.id == "xcode-apps" { try prep.stopTools(in: app.mountPoint) }
            try prep.stopTools(in: volume.MountPoint)
            let current = try state.mounts()
            guard mounts.allSatisfy({ current.nested(under: $0.mountPoint).isEmpty }) else {
                throw CommandError("nested mounts are still active", exitCode: 75)
            }
            _ = try verifiedMountedIDs(mounts: mounts)
            for mount in mounts.detachOrder {
                if !mount.readOnlyRuntime { try SystemVolumeSyncer().sync(mountPoint: mount.mountPoint) }
                _ = try unmount(managedMount: mount, dryRun: false, unlock: false)
            }
            let remaining = try state.attachments()
            let target = try ejectTarget(config, saved: saved)
            guard installed.allSatisfy({ remaining.attachments(of: $0.imagePath).isEmpty }),
                  target.DeviceNode == volume.DeviceNode,
                  try !sleep || target.devicesToConfirm() == volume.devicesToConfirm() else {
                throw CommandError("volume changed or image still attached", exitCode: 75)
            }
            try SystemVolumeSyncer().sync(mountPoint: config.root)
            if sleep { try prep.requireIdleSessions() }
            try prep.requireStoppedVMs(saved.components ?? [])
            try runOrThrow(["/usr/sbin/diskutil", "eject", volume.DeviceNode])
            if sleep { try confirmEjection(volume) }
            var waiting = MountLifecycleSnapshot(state: .waitingForVolume,
                rootPath: config.root, volumeUUID: saved.volumeUUID, mountedIDs: [])
            if sleep { waiting.verifiedEjectionAt = Date() }
            try writeLifecycleSnapshot(snapshot: waiting, config: config)
            return plans
        }
        if dryRun { return try work() }
        let plan = try MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
        // Release the lifecycle lock before macOS calls back into the agent.
        if sleep {
            do {
                try runOrThrow(["/usr/bin/pmset", "sleepnow"])
            } catch {
                throw CommandError("disk ejected, but the sleep request failed: \(describe(error))", exitCode: 69)
            }
        }
        return plan
    }
}
