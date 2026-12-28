import Darwin
import Foundation
import SQLite3

/// The version of the agent that runs. `brew upgrade` replaces the file, not the process.
struct AgentRecord: Codable {
    let version: String

    static func path(_ config: StorageConfig) -> String { config.applicationSupportDirectory + "/agent.json" }

    static func write(_ config: StorageConfig) throws {
        try RecordFile.write(AgentRecord(version: Version.current.version), to: path(config), config: config)
    }

    static func version(_ config: StorageConfig) -> String? {
        (RecordFile.read(path(config)) as AgentRecord?)?.version
    }
}

/// The macOS build of the last doctor run that passed.
struct DoctorRecord: Codable {
    let build: String
    /// The build that a notification already named.
    var announced: String?

    static let currentBuild: String = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }()

    static func path(_ config: StorageConfig) -> String { config.applicationSupportDirectory + "/doctor.json" }

    static func build(_ config: StorageConfig) -> String? { load(config)?.build }

    static func load(_ config: StorageConfig) -> DoctorRecord? { RecordFile.read(path(config)) }

    static func write(_ config: StorageConfig, build: String = currentBuild, announced: String? = nil) throws {
        try RecordFile.write(DoctorRecord(build: build, announced: announced), to: path(config), config: config)
    }

    static func isOutdated(_ config: StorageConfig) -> Bool {
        guard let build = build(config), !currentBuild.isEmpty else { return false }
        return build != currentBuild
    }
}

private enum RecordFile {
    static func read<T: Decodable>(_ path: String) -> T? {
        guard let node = try? StorageTransfer.info(path), node.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func write<T: Encodable>(_ value: T, to path: String, config: StorageConfig) throws {
        try StorageTransfer.checkPath(config.applicationSupportDirectory, below: config.home)
        try JSONEncoder().encode(value).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// Writes, reads and deletes a small file on a mounted image.
enum WriteProbe {
    static func failure(_ step: String, _ path: String, _ code: Int32) -> CommandError {
        CommandError("cannot \(step) on \(path): \(String(cString: strerror(code)))", exitCode: [ENOSPC, EDQUOT].contains(code) ? full : 74)
    }

    static let full: Int32 = 73

    static func run(_ entry: MountEntry) throws {
        let path = entry.mountPoint
        func failure(_ step: String) -> CommandError { Self.failure(step, path, errno) }
        let folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { throw failure("open the folder") }
        defer { close(folder) }
        // The descriptor is what counts. The path can lose its mount at any moment, and then the
        // file would land in the folder below it, on this Mac.
        var info = statfs()
        guard fstatfs(folder, &info) == 0 else { throw failure("check the volume") }
        let device = withUnsafePointer(to: &info.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard device == entry.device else {
            throw CommandError("\(path) is no longer the mounted image", exitCode: 75)
        }
        let name = ".macos-offload-probe-" + UUID().uuidString
        let file = openat(folder, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw failure("create a file") }
        defer { close(file) }
        var removed = false
        defer { if !removed { unlinkat(folder, name, 0) } }
        let data = Array(name.utf8)
        let written = write(file, data, data.count)
        // A short write sets no error. It means that there was no more room.
        guard written < 0 || written == data.count else { throw Self.failure("write", path, ENOSPC) }
        guard written == data.count, fsync(file) == 0 else { throw failure("write") }
        var back = [UInt8](repeating: 0, count: data.count)
        guard pread(file, &back, back.count, 0) == back.count, back == data else { throw failure("read back") }
        guard unlinkat(folder, name, 0) == 0 else { throw failure("delete a file") }
        removed = true
    }
}

extension MountActions {
    static let macOSUpdated = "macOS was updated since the last check"
    static let turnedOff = "macOS does not start it. Open System Settings > General > Login Items & Extensions, "
        + "allow macos-offload in the background, then run macos-offload mounts repair --load"

    /// The SSD is absent or locked. Anything else that stops the identity check is a fault.
    func offlineCheck(_ error: Error, config: StorageConfig) -> DoctorCheck? {
        let detail = describe(error)
        guard detail.hasPrefix(Self.rootUnavailable) else { return nil }
        if detail.hasPrefix(Self.lockedVolume) {
            return DoctorCheck(.offline, "The SSD is locked. Unlock it in Finder or Disk Utility to continue.", detail: detail)
        }
        // The disk is there and the folder is not.
        if let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager),
           let root = try? relocatedRoot(saved: saved), !root.isEmpty { return nil }
        return DoctorCheck(.offline, "The SSD is not connected. Connect it to continue.", detail: detail)
    }

    /// What the user notices while the SSD is away.
    func disconnectedMessage(config: StorageConfig, saved: MountConfiguration) -> String {
        let names = ["jetbrains": "JetBrains", "rustup": "Rust", "docker": "Docker", "orbstack": "OrbStack", "colima": "Colima",
                     "android-sdk": "Android SDK", "android-avd": "Android emulators"]
        let xcode = ["xcode-apps", "runtimes", "runtime-image"]
        let installed = (try? Components.installedIDs(saved: saved)) ?? []
        // Their own settings decide. This tool does not move their data.
        let vms = ["docker", "orbstack"].filter { VMData.isOnDisk($0, home: config.home, root: saved.rootPath) }
        let tools = Components.all.filter { component in
            let id = component.id
            return vms.contains(id) || (installed.contains(id) && component.tier == .yolo && !xcode.contains(id))
        }.map { names[$0.id] ?? $0.id }
        let message = "Builds and simulators stop until it is back."
        return tools.isEmpty ? message : message + " Also: " + tools.joined(separator: ", ") + "."
    }

    /// macOS hides a disk from a background program without asking. The error alone does not say so.
    func privacyHint(_ error: Error, config: StorageConfig) -> String? {
        let current = effectiveConfig(config).root
        let text = describe(error)
        let folder = opendir(current)
        let refused = folder == nil && errno == EPERM
        if let folder { closedir(folder) }
        let named = text.localizedCaseInsensitiveContains("operation not permitted")
            && (text.contains(current) || text.contains("attach"))
        guard refused || named else { return nil }
        return "macOS may be blocking macos-offload from the SSD. Open System Settings > Privacy & Security, allow it under "
            + "Files & Folders or Full Disk Access, then run macos-offload mounts repair --load"
    }

    /// Everything on this Mac that can be wrong with or without the SSD.
    func localChecks(config: StorageConfig) -> [DoctorCheck] {
        findLocalChecks(config: config).map { check in
            var check = check
            check.isAboutThisMac = true
            return check
        }
    }

    private func findLocalChecks(config: StorageConfig) -> [DoctorCheck] {
        let file = config.mountUserLaunchAgentPath
        var checks: [DoctorCheck] = []
        if fileManager.fileExists(atPath: file) {
            checks.append(DoctorCheck(.pass, "Mount user LaunchAgent exists", detail: file))
        } else {
            let detail = "run macos-offload mounts repair --load to write \(file)"
            checks.append(DoctorCheck(.fail, "Mount user LaunchAgent is missing", detail: detail))
        }
        checks += agentChecks(config) + LegacyInstall(config: config).checks()
        guard let saved = try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager) else { return checks }
        let given = config.replacingRoot(saved.rootPath)
        if let mounts = try? ManagedMounts.installed(config: given, fileManager: fileManager),
           let ids = localFiles(mounts, config: given), !ids.isEmpty {
            let warning = Self.localFilesWarning(ids, config: given)
            checks.append(DoctorCheck(.warn, warning.label, detail: warning.detail))
        }
        if DoctorRecord.isOutdated(config) {
            checks.append(DoctorCheck(.warn, Self.macOSUpdated, detail: "run macos-offload doctor"))
        }
        return checks + productChecks(saved, config: given)
    }

    /// Products whose version or own settings can keep them from using the SSD safely.
    private func productChecks(_ saved: MountConfiguration, config: StorageConfig) -> [DoctorCheck] {
        var checks: [DoctorCheck] = []
        let home = config.home
        if let problem = VMData.orbStackProblem(home: home, ids: saved.components ?? [], root: saved.rootPath) {
            checks.append(DoctorCheck(.warn, problem.label, detail: problem.detail))
        }
        guard saved.components?.contains("ollama") == true,
              let folder = Components.mounts(ids: ["ollama"], config: config).first?.mountPoint else { return checks }
        func isOther(_ path: String) -> Bool {
            Components.otherFolder("ollama", than: folder, home: home, environment: ["OLLAMA_MODELS": path]) != nil
        }
        // The variables of this user say nothing about another home.
        let isHome = environment["HOME"].map { PathMatching.same($0, home) } == true
        if isHome, let path = environment["OLLAMA_MODELS"], isOther(path) {
            checks.append(DoctorCheck(.warn, "Ollama is set to another folder", detail: "OLLAMA_MODELS is set to \(path), "
                + "but the SSD is used at \(folder). To use it, remove that setting and restart Ollama"))
        }
        // The app ignores a folder that is not there.
        if let path = OllamaApp.models(home: home), isOther(path), fileManager.fileExists(atPath: path) {
            checks.append(DoctorCheck(.warn, "The Ollama app is set to another folder", detail: "It uses \(path), "
                + "but the SSD is used at \(folder). To use it, choose \(folder) as the model location in the settings of the Ollama app"))
        }
        return checks
    }

    /// The components with files in their bare folder on this Mac. Nil when that is unknown.
    func localFiles(_ mounts: [ManagedMount], config: StorageConfig) -> [String]? {
        guard let table = try? state.mounts() else { return nil }
        return mounts.filter { mount in
            let path = mount.mountPoint
            guard table.entry(at: path) == nil, table.nested(under: path).isEmpty,
                  (try? StorageTransfer.checkPath(path, below: config.home)) != nil,
                  let entries = try? StorageTransfer.entries(path) else { return false }
            return !entries.isEmpty
        }.map(\.id)
    }

    /// The same words in the notification, status and doctor.
    static func localFilesWarning(_ ids: [String], config: StorageConfig) -> (label: String, detail: String) {
        ("Local files in \(ids.sorted().joined(separator: ", "))",
         "Reconnect and keep local files in a separate backup.\n" + AgentLifecycle.repairCommand(config))
    }

    private func agentChecks(_ config: StorageConfig) -> [DoctorCheck] {
        let running = "Mount agent is running"
        let stopped = "Mount agent is not running"
        // Finder's eject is answered by the agent.
        let eject = ". Until then eject the SSD with macos-offload eject, not with Finder"
        do {
            guard let output = try agentPrint(config: config) else {
                if agentIsTurnedOff(config) { return [DoctorCheck(.fail, "Mount agent is turned off", detail: Self.turnedOff + eject)] }
                guard fileManager.fileExists(atPath: config.mountUserLaunchAgentPath) else { return [] }
                // An install without --load leaves the agent off until the next login.
                return [DoctorCheck(.warn, running, detail: "no, it starts at the next login. To start it now, run macos-offload mounts repair --load" + eject)]
            }
            guard output.contains("\tpid = ") || output.contains("\n\tstate = running") else {
                let log = "\(config.home)/Library/Logs/macos-offload-mounts-user.err"
                // launchd needs a moment between a load, or a crash, and the next start.
                guard let status = TextParsers.launchctlLastExitStatus(from: output), status != 0 else {
                    return [DoctorCheck(.warn, stopped, detail: "macOS has loaded it and starts it in a moment. If this stays, run macos-offload mounts repair --load")]
                }
                return [DoctorCheck(.fail, stopped, detail: "it ended with exit status \(status). See \(log), then run macos-offload mounts repair --load")]
            }
            let checks = [DoctorCheck(.pass, running)]
            let own = Version.current.version
            // 0.3.3 and older wrote no record.
            let other = AgentRecord.version(config)
            guard other != own else { return checks }
            return checks + [DoctorCheck(.warn, "Mount agent is another version",
                detail: "it runs \(other ?? "an older version"), this tool is \(own). Run macos-offload mounts repair --load" + (other == nil ? eject : ""))]
        } catch {
            return [DoctorCheck(.warn, running, detail: describe(error))]
        }
    }

    /// Turned off in System Settings, or with `launchctl disable`.
    func agentIsTurnedOff(_ config: StorageConfig) -> Bool {
        guard let result = try? runner.run("/bin/launchctl", arguments: ["print-disabled", "gui/\(getuid())"], environment: [:]),
              result.succeeded else { return false }
        let label = "\"\(config.mountUserLaunchAgentLabel)\" => "
        return result.stdout.contains(label + "disabled") || result.stdout.contains(label + "true")
    }

    /// Doctor only: a mounted image can look healthy and still refuse every write.
    func writeChecks(config: StorageConfig) -> [DoctorCheck] {
        guard let mounts = try? ManagedMounts.installed(config: config, fileManager: fileManager),
              let table = try? state.mounts(), let attachments = try? state.attachments() else { return [] }
        var checks: [DoctorCheck] = []
        for mount in mounts where !mount.readOnlyRuntime {
            guard let entry = table.entry(at: mount.mountPoint),
                  attachments.show(mount, probe: probe) else { continue }
            let label = "Mount \(mount.id) accepts writes"
            do {
                try writeProbe(entry)
                checks.append(DoctorCheck(.pass, label))
            } catch let error as CommandError where error.exitCode == 75 {
                checks.append(DoctorCheck(.warn, label, detail: "not checked: " + error.message))
            } catch let error as CommandError where error.exitCode == WriteProbe.full {
                checks.append(DoctorCheck(.fail, label, detail: fullDetail(mount, config: config)))
            } catch {
                checks.append(DoctorCheck(.fail, label, detail: describe(error) + ". Run macos-offload mounts repair"))
            }
        }
        return checks
    }

    /// An image can reach its own limit, or the SSD below it can be full.
    private func fullDetail(_ mount: ManagedMount, config: StorageConfig) -> String {
        guard reserve.check(config: config, fileManager: fileManager).status == .fail else {
            return "The \(mount.id) image is full. Delete files that you do not need in \(mount.mountPoint)"
        }
        let release = fileManager.fileExists(atPath: config.spaceReservePath)
            ? " For some room to start with, run macos-offload mounts reserve --release." : ""
        return "The SSD is full. Delete files on it that you do not need.\(release) "
            + "After you delete files inside an image, run macos-offload mounts compact --detach to give their space back to the SSD"
    }
}

/// Where Docker Desktop and OrbStack keep their disk, from their own settings.
enum VMData {
    static func settings(_ id: String, home: String) -> String {
        home + (id == "docker" ? "/Library/Group Containers/group.com.docker/settings-store.json" : "/.orbstack/vmconfig.json")
    }

    static func location(_ id: String, home: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: settings(id, home: home))),
              let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        // Docker has written its keys in both spellings.
        let keys = id == "docker" ? ["diskimagelocation", "datafolder"] : ["data_dir"]
        for key in keys {
            if let value = settings.first(where: { $0.key.lowercased() == key })?.value as? String, value.hasPrefix("/") { return value }
        }
        return nil
    }

    static func isOnDisk(_ id: String, home: String, root: String) -> Bool {
        guard let data = location(id, home: home) else { return false }
        return PathMatching.same(data, root) || PathMatching.isDescendant(data, of: volume(root))
    }

    /// `--profile yolo` selects OrbStack on every Mac, also where nobody uses it.
    static func hasOrbStack(home: String) -> Bool {
        (orbStackApps(home: home) + [settings("orbstack", home: home)]).contains { access($0, F_OK) == 0 }
    }

    private static func orbStackApps(home: String) -> [String] { [home, ""].map { $0 + "/Applications/OrbStack.app" } }

    /// Only for an install that uses OrbStack, or when its data is on the disk already.
    static func orbStackProblem(home: String, ids: [String], root: String) -> (label: String, detail: String)? {
        let isSelected = ids.contains("orbstack") && hasOrbStack(home: home)
        return isSelected || isOnDisk("orbstack", home: home, root: root) ? orbStackProblem(home: home) : nil
    }

    /// Why this OrbStack must not keep its data on a disk that can be unplugged. The release notes
    /// of 2.2.4 say: "Fixed disconnected data drives being replaced with an empty disk".
    static func orbStackProblem(home: String) -> (label: String, detail: String)? {
        let danger = "can replace a disconnected data drive with an empty disk"
        let app = orbStackApps(home: home).first { access($0, F_OK) == 0 }
        let file: String = (app ?? "") + "/Contents/Info.plist"
        let data: Data = (try? Data(contentsOf: URL(fileURLWithPath: file))) ?? Data()
        let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        guard let version = info?["CFBundleShortVersionString"] as? String, version.first?.isNumber == true else {
            return ("The version of OrbStack is unknown", "Versions before 2.2.4 \(danger). "
                + "Check in OrbStack that you have 2.2.4 or later before you keep its data on the SSD")
        }
        guard version.compare("2.2.4", options: .numeric) == .orderedAscending else { return nil }
        return ("OrbStack is too old for the SSD", "OrbStack \(version) \(danger). "
            + "Update it to 2.2.4 or later before you keep its data on the SSD")
    }

    /// The volume of a saved root, also while it is away.
    static func volume(_ root: String) -> String {
        let parts = root.split(separator: "/")
        return parts.count > 2 && parts[0] == "Volumes" ? "/Volumes/" + parts[1] : root
    }
}

/// The app of Ollama keeps its settings in a database, and starts its server with them. When the
/// folder there is missing, the server uses the usual folder without a word.
enum OllamaApp {
    /// The model folder that the user chose. Nil without one, or when nobody can tell.
    static func models(home: String) -> String? {
        let file = home + "/Library/Application Support/Ollama/db.sqlite"
        guard access(file, R_OK) == 0, let path = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        // While the app runs, its last changes are in the log. Otherwise a reader would make the log.
        let isOpen = ["-wal", "-shm"].allSatisfy { access(file + $0, F_OK) == 0 }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let options = isOpen ? "?mode=ro" : "?mode=ro&immutable=1"
        guard sqlite3_open_v2("file:" + path + options, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(database, "SELECT models FROM settings LIMIT 1", -1, &query, nil) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_ROW, let text = sqlite3_column_text(query, 0) else { return nil }
        let folder = String(cString: text)
        return folder.isEmpty ? nil : folder
    }
}
