import Darwin
import Foundation

struct EjectPreparation {
    let runner: CommandRunning
    var timeout: TimeInterval = 60
    var profiles: [String] = []
    /// Asked for every call of simctl, because the Xcode can be on the SSD.
    var developer: () -> [String: String]? = { [:] }
    var parent: @Sendable (pid_t) -> pid_t? = { EjectPreparation.parent(of: $0) }

    struct Tool: Equatable {
        let uid: uid_t
        let pid: pid_t
        let path: String

        /// The name of the program. A login shell has a dash in front.
        var name: String {
            let last = (path as NSString).lastPathComponent
            return last.hasPrefix("-") ? String(last.dropFirst()) : last
        }
        var label: String { "\(name) (PID \(pid))" }
        /// The first process of a booted simulator.
        var isSimulator: Bool { path.contains("launchd_sim") }
    }

    private func checked(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) throws -> String {
        let result = try runner.run(executable, arguments: arguments, environment: environment, timeoutSeconds: min(30, max(1, timeout)))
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
            for id in Self.components(usedBy: tool) { busy[id] = "\(tool.path) (PID \(tool.pid))" }
        }
        if let app = busy["derived-data"] ?? busy["previews"] ?? busy["device-support"] {
            busy["xcode-apps"] = app
        }
        return busy
    }

    /// What a build or test session uses, by the name of its program.
    static func components(usedBy tool: Tool) -> [String] {
        switch (tool.path as NSString).lastPathComponent {
        case "xcodebuild", "swift-build", "swift-frontend": return ["archives", "derived-data", "previews", "test-devices"]
        case "swift-test", "xctest": return ["derived-data", "test-devices", "devices"]
        case "devicectl", "ios-deploy": return Components.deviceSupport
        case "XCPreviewAgent", "XCPreviewAgentRunner": return ["previews"]
        case "Xcode": return ["derived-data", "archives", "previews"] + Components.deviceSupport
        default: return []
        }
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

    /// Asks tools that run from these folders to end, and returns the ones that did.
    @discardableResult
    func stopTools(in root: String) throws -> [Tool] {
        func tools() throws -> [Tool] {
            try processes().filter {
                $0.uid == getuid() && $0.pid > 1 && $0.pid != getpid() && PathMatching.isDescendant($0.path, of: root)
            }
        }
        let stopping = try tools()
        for tool in stopping {
            guard try tools().contains(tool) else { continue }
            _ = try checked("/bin/kill", ["-TERM", String(tool.pid)])
        }
        do {
            try waitUntil("tools on \(root) are still running") { try tools().isEmpty }
        } catch let error as CommandError where error.exitCode == 75 {
            let names = try tools().map(\.label).joined(separator: ", ")
            throw CommandError("\(error.message). Quit them and try again: \(names)", exitCode: 75)
        }
        return stopping
    }

    private struct Listing: Decodable {
        struct Device: Decodable { let udid: String; let state: String }
        let devices: [String: [Device]]
    }

    private func active(at path: String) throws -> [Listing.Device] {
        guard let environment = developer() else {
            // Somebody removed the Xcode while they ran.
            guard try !processes().contains(where: \.isSimulator) else {
                throw CommandError("a simulator is running, and no Xcode is there to shut it down. Restart the Mac and try again.", exitCode: 75)
            }
            return []
        }
        let output = try checked("/usr/bin/xcrun", ["simctl"] + profiles + ["--set", path, "list", "devices", "-j"], environment: environment)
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
            _ = try checked("/usr/bin/xcrun", prefix + ["shutdown", device.udid], environment: developer() ?? [:])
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

extension EjectPreparation {
    struct Holder: Equatable {
        let pid: pid_t
        let name: String
        /// Its working folder is on the disk.
        let isInFolder: Bool
        let path: String
    }

    /// Programs of this user that keep the disk in use, from `lsof`. Only a help for the message:
    /// without an answer the list is empty, and the eject itself still refuses a busy disk.
    func holders(on paths: [String], ignoring toolFolders: [String]) -> [Holder] {
        findHolders(on: paths, ignoring: toolFolders) ?? []
    }

    /// Who has something open on a disk.
    struct DiskUse {
        /// The value says whether the working folder is there.
        let used: [pid_t: Bool]
        let running: [Tool]
    }

    /// Nil when lsof gave no answer.
    func diskUse(on paths: [String]) -> DiskUse? {
        // Without a path lsof lists every open file of the Mac.
        guard !paths.isEmpty else { return (try? processes()).map { DiskUse(used: [:], running: $0) } }
        // lsof exits with 1 when one of the paths has no user, so its output is what counts.
        guard let result = try? runner.run("/usr/sbin/lsof", arguments: ["-w", "+fg", "-F", "pufGn"] + paths,
                                           environment: [:], timeoutSeconds: 10),
              result.exitCode != 124, let running = try? processes() else { return nil }
        var used: [pid_t: Bool] = [:]
        var pid: pid_t = 0
        var file = ""
        for line in result.stdout.split(separator: "\n") {
            let value = line.dropFirst()
            switch line.first {
            case "p": pid = pid_t(value) ?? 0
            case "f":
                file = String(value)
                if Int(file) == nil { used[pid] = used[pid] == true || file == "cwd" }
            case "G":
                // Files opened only to be told about changes do not keep a disk busy.
                let flags = value.split(separator: ";").first.flatMap { Int($0.dropFirst(2), radix: 16) } ?? 0
                if Int(file) != nil, flags & Int(O_EVTONLY) == 0 { used[pid] = used[pid] ?? false }
            default: break
            }
        }
        return DiskUse(used: used, running: running)
    }

    /// Nil when lsof gave no answer.
    func findHolders(on paths: [String], ignoring toolFolders: [String]) -> [Holder]? {
        diskUse(on: paths).map { holders($0, ignoring: toolFolders) }
    }

    func holders(_ use: DiskUse, ignoring toolFolders: [String]) -> [Holder] {
        let simulators = Set(use.running.filter(\.isSimulator).map(\.pid))
        return use.running.filter { tool in
            use.used[tool.pid] != nil && tool.uid == getuid() && tool.pid != getpid() && !Self.leavesByItself(tool)
                && !isBelow(simulators, tool.pid)
                && !toolFolders.contains { PathMatching.isDescendant(tool.path, of: $0) }
        }.map { Holder(pid: $0.pid, name: $0.name, isInFolder: use.used[$0.pid] == true, path: $0.path) }
    }

    /// A booted simulator that has a file open there, or whose devices are in one of these folders.
    func hasSimulator(_ use: DiskUse, folders: [String]) throws -> Bool {
        let simulators = use.running.filter { $0.isSimulator && $0.uid == getuid() }.map(\.pid)
        let roots = Set(simulators)
        if use.used.keys.contains(where: { roots.contains($0) || isBelow(roots, $0) }) { return true }
        // It has just started, or its programs are idle.
        return try simulators.contains { pid in
            let arguments = try runner.run("/bin/ps", arguments: ["-ww", "-o", "args=", "-p", String(pid)], environment: [:], timeoutSeconds: 5).stdout
            return folders.contains { arguments.contains($0 + "/") }
        }
    }

    /// A booted simulator with a runtime in one of these folders, wherever its devices are.
    func runsSimulator(from runtimes: [String], _ running: [Tool]) -> Bool {
        let simulators = Set(running.filter(\.isSimulator).map(\.pid))
        return running.contains { tool in
            runtimes.contains { PathMatching.isDescendant(tool.path, of: $0) } && (simulators.contains(tool.pid) || isBelow(simulators, tool.pid))
        }
    }

    /// Every program of a simulator comes from its launchd_sim. The path in `ps` does not always tell.
    private func isBelow(_ ancestors: Set<pid_t>, _ pid: pid_t) -> Bool {
        var current = pid
        for _ in 0..<32 {
            guard !ancestors.isEmpty, let next = parent(current), next > 1 else { return false }
            if ancestors.contains(next) { return true }
            current = next
        }
        return false
    }

    static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// Parts of macOS, simulators and this tool. They let go when asked.
    private static func leavesByItself(_ tool: Tool) -> Bool {
        let system = ["/System/Library/", "/usr/libexec/", "/usr/sbin/", "/Library/Apple/"]
        let simulator = ["/CoreSimulator", ".simruntime/", "/Simulator.app/"]
        // How `ps` shows a program that is ending. Nobody can quit it, and the eject waits for it.
        let isEnding = ["<defunct>", "<exiting>"].contains(tool.path) || (tool.path.hasPrefix("(") && tool.path.hasSuffix(")"))
        return isEnding || tool.name == "macos-offload" || tool.name.hasPrefix("launchd_sim")
            || system.contains { (part: String) in tool.path.hasPrefix(part) }
            || simulator.contains { (part: String) in tool.path.contains(part) }
    }

    /// One line per program with what to do about it. Never shows arguments: they can hold passwords.
    func advice(_ holders: [Holder]) -> String {
        let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu"]
        var seen: Set<String> = []
        var lines: [String] = []
        for holder in holders {
            var (name, step) = (holder.name, "quit it")
            if let app = holder.path.components(separatedBy: "/").first(where: { $0.hasSuffix(".app") }) {
                // The helpers of an app end with the app.
                name = String(app.dropLast(4))
                guard seen.insert(name).inserted else { continue }
            } else if holder.isInFolder, shells.contains(name) {
                step = "cd out of it or close it"
            } else if name == "java", let arguments = try? checked("/bin/ps", ["-ww", "-o", "args=", "-p", String(holder.pid)]),
                      arguments.contains("GradleDaemon") {
                (name, step) = ("Gradle daemon", "run gradle --stop")
            }
            lines.append("  \(step): \(name) (PID \(holder.pid))")
        }
        return lines.joined(separator: "\n")
    }
}

extension MountActions {
    struct ExternalVolume: Decodable {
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

    func ejectTarget(_ config: StorageConfig, saved: MountConfiguration) throws -> ExternalVolume {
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
        guard try !volume.devicesToConfirm().contains(where: diskExit.isConnected),
              try !state.mounts().contains(where: {
                  $0.device == volume.DeviceNode || PathMatching.same($0.mountPoint, volume.MountPoint)
              }) else {
            throw CommandError("cannot confirm ejection of \(volume.DeviceNode), sleep was not requested", exitCode: 75)
        }
    }

    /// The Xcode closes after the runtimes, so then it is not what macOS uses.
    private func names(_ busy: [ManagedRelease.Outcome], runtimes: [ManagedMount]) -> String {
        let others = busy.map(\.id).filter { id in !runtimes.contains { $0.id == id } && (runtimes.isEmpty || id != "xcode-apps") }
        return ((runtimes.isEmpty ? [] : ["the simulator runtimes"]) + others).joined(separator: ", ")
    }

    /// macOS keeps a disk open for a moment after the images are gone.
    private func ejectWhenIdle(_ volume: ExternalVolume, uuid: String, prep: EjectPreparation) throws {
        let deadline = Date() + ejectPatience
        while true {
            try PowerWindow.check()
            guard let refusal = try diskExit.eject(volume.DeviceNode) else { return }
            guard Date() < deadline else {
                let inUse = prep.advice(prep.holders(on: [volume.MountPoint], ignoring: []))
                guard !inUse.isEmpty else { throw CommandError(refusal, exitCode: 75) }
                throw CommandError("The SSD is in use. To continue:\n\(inUse)\n\(refusal)", exitCode: 75)
            }
            usleep(500_000)
            // Another disk can get the number meanwhile.
            let info = try runner.run("/usr/sbin/diskutil", arguments: ["info", "-plist", uuid], environment: [:])
            let now = try? PropertyListDecoder().decode(ExternalVolume.self, from: Data(info.stdout.utf8))
            guard info.succeeded, let now, now.DeviceNode == volume.DeviceNode, !now.Internal,
                  now.VolumeUUID.caseInsensitiveCompare(uuid) == .orderedSame else {
                throw CommandError("the SSD changed while it was busy. Check Disk Utility before you unplug it.", exitCode: 75)
            }
        }
    }

    /// The SSD stays, so its images have to work again. The caller holds the lock.
    private func mountedAgain(_ ids: [String], after error: Error, config: StorageConfig) -> CommandError {
        let code = (error as? CommandError)?.exitCode ?? 70
        var message = describe(error)
        guard fileManager.fileExists(atPath: effectiveConfig(config).root) else { return CommandError(message, exitCode: code) }
        let failure: Error?
        do {
            _ = try reconcileLocked(config: config, dryRun: false, createImages: false, selection: nil)
            failure = nil
        } catch { failure = error }
        let table = try? state.mounts()
        let missing = Components.mounts(ids: ids, config: config).filter { table?.entry(at: $0.mountPoint) == nil }.map(\.id)
        if missing.isEmpty {
            message += "\nEverything is mounted again."
        } else {
            message += "\nNot mounted: \(missing.joined(separator: ", ")). Run \(AgentLifecycle.repairCommand(config))"
            if let failure { message += "\n" + describe(failure) }
        }
        return CommandError(message, exitCode: code)
    }

    public func eject(config given: StorageConfig, dryRun: Bool, sleep: Bool = false) throws -> [String] {
        func work() throws -> [String] {
            try MountOperation.requireClear(given)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager) else {
                throw CommandError("nothing is installed", exitCode: 78)
            }
            let config = effectiveConfig(given)
            if !fileManager.fileExists(atPath: config.root), try relocatedRoot(saved: saved) == nil {
                throw CommandError("The SSD is not connected. There is nothing to eject.", exitCode: 69)
            }
            let volume = try ejectTarget(config, saved: saved)
            let installed = try ManagedMounts.installed(config: config)
            let table = try state.mounts()
            let mounts = installed.filter { table.entry(at: $0.mountPoint) != nil }
            _ = try verifiedMountedIDs(mounts: mounts)
            let vms = machines(on: volume.MountPoint, home: config.home, saved: saved)
            let prep = preparation(config, mounts: installed)
            // Folders whose programs are stopped below. Everything else has to leave by itself.
            let toolFolders = mounts.filter { $0.id == "xcode-apps" || $0.imagePath.hasPrefix(config.root + "/Tools/") }.map(\.mountPoint)
                + [volume.MountPoint]
            let scope = EjectScope(volume: volume.MountPoint, device: volume.DeviceNode, mounts: mounts, installed: installed,
                                   config: config, saved: saved)
            let sets = mounts.filter { ["devices", "test-devices"].contains($0.id) }
            var plans = sets.map { "Shut down simulators in \($0.mountPoint) and wait for shutdown" }
            let steps = ["Flush and detach managed images", "Eject \(volume.DeviceNode)"]
            if sleep {
                _ = try volume.devicesToConfirm()
                plans.insert("Check for active Xcode sessions, builds and tests", at: 0)
            }
            let ending = steps + (sleep ? ["Confirm ejection and request system sleep"] : [])
            if dryRun {
                let running = try prep.processes().filter { tool in
                    tool.uid == getuid() && toolFolders.contains { PathMatching.isDescendant(tool.path, of: $0) }
                }
                let inUse = try blockers(scope, stopped: toolFolders, prep: prep)
                return (inUse.isEmpty ? [] : ["In use now, so eject would stop first. To continue:\n" + inUse])
                    + plans + running.map { "Stop " + $0.label } + ending
            }
            try prep.requireStoppedVMs(vms)
            if sleep { try prep.requireIdleSessions() }
            let inUse = try blockers(scope, stopped: toolFolders, prep: prep)
            guard inUse.isEmpty else {
                throw CommandError("The SSD is in use. Nothing was stopped. To continue:\n" + inUse, exitCode: 75)
            }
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
            for folder in toolFolders { plans += try prep.stopTools(in: folder).map { "Stopped " + $0.label } }
            _ = try verifiedMountedIDs(mounts: mounts)
            for mount in mounts { try StorageTransfer.checkPath(mount.mountPoint, below: config.home) }
            let closed = mounts.map(\.id)
            do {
                func users() -> String {
                    prep.advice(prep.holders(on: [volume.MountPoint] + mounts.map(\.mountPoint), ignoring: []))
                }
                // macOS uses a runtime for up to minutes after its last simulator, and an Xcode after a build.
                var end: ContinuousClock.Instant = .now + .seconds(systemPatience)
                let prepared: ContinuousClock.Instant = .now + .seconds(preparationPatience)
                let runtimes = mounts.filter(\.isRuntime)
                var hasSaidSo = false
                var hasNamedPreparation = false
                let left = closeImages(mounts, config: config, flusher: MountFlusher(state: state)) { failed, closedAny in
                    if isStopped() { return true }
                    if closedAny { return false }
                    let busyRuntimes = runtimes.filter { runtime in failed.contains { $0.id == runtime.id } }
                    let running = try? prep.processes()
                    guard users().isEmpty,
                          running.map({ prep.runsSimulator(from: busyRuntimes.map(\.mountPoint), $0) }) != true else { return true }
                    if .now < prepared, let running, !preparation(in: busyRuntimes, running).isEmpty {
                        if !hasNamedPreparation {
                            onStep?("macOS is preparing a simulator runtime, which can take minutes. Eject goes on after that. Ctrl-C stops the eject")
                        }
                        hasNamedPreparation = true
                        // The other parts of macOS let go only after it.
                        end = .now + .seconds(systemPatience)
                        return false
                    }
                    guard .now < end else { return true }
                    if !hasSaidSo {
                        onStep?("macOS is still using \(names(failed, runtimes: busyRuntimes)). Waiting up to \(Int(systemPatience)) seconds")
                    }
                    hasSaidSo = true
                    return false
                }
                if !left.isEmpty, isStopped() { throw CommandError("Stopped. The SSD was not ejected.", exitCode: 130) }
                if let error = left.first?.error {
                    let busy = users()
                    let inUse = busy.isEmpty ? "" : "The SSD is in use. To continue:\n\(busy)\n"
                    let leftRuntimes = runtimes.filter { runtime in left.contains { $0.id == runtime.id } }
                    let onlyBusy = left.allSatisfy { $0.error?.exitCode == 75 }
                    let work = systemWork(in: leftRuntimes)
                        ?? (busy.isEmpty && onlyBusy ? "A system process keeps \(names(left, runtimes: leftRuntimes)) in use. Try again in a few minutes." : nil)
                    throw CommandError(inUse + (work.map { $0 + "\n" } ?? "") + left.compactMap { $0.error?.message }.joined(separator: "\n"), exitCode: error.exitCode)
                }
                let remaining = try state.attachments()
                let target = try ejectTarget(config, saved: saved)
                guard installed.allSatisfy({ remaining.attachments(of: $0, probe: probe).isEmpty }),
                      target.DeviceNode == volume.DeviceNode,
                      try !sleep || target.devicesToConfirm() == volume.devicesToConfirm() else {
                    throw CommandError("volume changed or image still attached", exitCode: 75)
                }
                try SystemVolumeSyncer().sync(mountPoint: config.root)
                if sleep { try prep.requireIdleSessions() }
                try prep.requireStoppedVMs(vms)
                try ejectWhenIdle(volume, uuid: saved.volumeUUID, prep: prep)
            } catch {
                throw mountedAgain(closed, after: error, config: given)
            }
            if sleep { try confirmEjection(volume) }
            var waiting = MountLifecycleSnapshot(state: .waitingForVolume,
                rootPath: config.root, volumeUUID: saved.volumeUUID, mountedIDs: [])
            if sleep { waiting.verifiedEjectionAt = Date() }
            try writeLifecycleSnapshot(snapshot: waiting, config: config)
            return plans + ending
        }
        if dryRun { return try work() }
        let plan = try MountLifecycleFiles.withLock(config: given, fileManager: fileManager) {
            // Ctrl-C waits until the closed images are mounted again.
            let interrupts = InterruptHold()
            interrupts.begin()
            defer { interrupts.release() }
            return try pausingLegacyAgents(given, work)
        }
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
