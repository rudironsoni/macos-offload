import Darwin
import Foundation

extension XcodesCompatibilityActions {
    private func storage(_ given: StorageConfig, apps: Bool) throws -> StorageConfig {
        try MountOperation.requireClear(given)
        let actions = MountActions(runner: runner)
        let config = try actions.resolvedConfig(given)
        guard try StorageTransfer.info(config.root).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true else {
            throw CommandError("connect the configured SSD before using Xcodes", exitCode: 69)
        }
        try StorageTransfer.checkAPFS(config.root)
        try StorageTransfer.checkPath(config.xcodeRoot, below: config.root)
        if apps, try config.appsDirectory() == config.appMount {
            let mount = Components.mounts(ids: ["xcode-apps"], config: config)
            try StorageTransfer.checkPath(config.appMount, below: config.home)
            _ = try actions.verifiedMountedIDs(mounts: mount)
        }
        return config
    }

    /// Keep terminal input and output attached. Xcodes alone handles authentication.
    private func interactive(_ path: String, _ arguments: [String], env: [String: String]) throws {
        let code = try SystemCommandRunner().runAttached(path, arguments: arguments,
                                                         environment: environment.merging(env) { _, value in value })
        guard code == 0 else { throw ExitRequested(code: code) }
    }

    /// Copy to a hidden name, check the copy, then publish it. A failed copy can hold many
    /// gigabytes, so remove it, or say where it is when the disk no longer lets us.
    private func publishCopy(of source: String, to dest: String, as stage: String, verify: () throws -> Void) throws {
        let folder = (stage as NSString).deletingLastPathComponent
        let device = try StorageTransfer.info(folder)?.st_dev
        do {
            try fileManager.copyItem(atPath: source, toPath: stage)
            try verify()
            try StorageTransfer.renameExclusive(stage, dest)
        } catch {
            // After the disk went away the same path can be an empty folder on this Mac.
            if let node = try? StorageTransfer.info(folder), node.st_dev == device {
                try? StorageTransfer.removeTree(stage, using: fileManager)
                if case .success(nil) = Result(catching: { try StorageTransfer.info(stage) }) { throw error }
            }
            throw CommandError("\((error as? CommandError)?.message ?? error.localizedDescription)\n"
                + "An unfinished copy may remain at \(stage). Delete it when the disk is back.",
                exitCode: (error as? CommandError)?.exitCode ?? 74)
        }
    }

    /// Copies that an interrupted run could not remove. Another run may still be writing one.
    private func unfinishedCopies(in folder: String, prefix: String) -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(prefix) }.sorted()
            .map { "Unfinished copy at \(folder)/\($0). Delete it if no other copy is running." }
    }

    /// The unfinished copies can be the reason that the disk is full.
    private func requireSpace(_ bytes: Int64, on config: StorageConfig, unfinished: [String]) throws {
        do {
            try StorageTransfer.checkSpace(needed: bytes, available: SpaceReserve.volumeFreeBytes(at: config.root), path: config.root)
        } catch let error as CommandError {
            throw CommandError(([error.message] + unfinished).joined(separator: "\n"), exitCode: error.exitCode)
        }
    }

    /// Where macOS keeps a running download of any app. TMPDIR does not change it.
    public static var downloadCache: String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return NSTemporaryDirectory() }
        return URL(fileURLWithFileSystemRepresentation: buffer, isDirectory: true, relativeTo: nil).standardizedFileURL.path
    }

    public func download(_ version: String, config given: StorageConfig, runtime: Bool, dryRun: Bool,
                         cache: String = Self.downloadCache,
                         freeBytes: (String) throws -> Int64 = SpaceReserve.volumeFreeBytes) throws -> [String] {
        guard !version.isEmpty, !version.hasPrefix("-"), !version.contains("/"), !version.contains("\n") else {
            throw CommandError("provide a version, for example 27.0 or 'iOS 17.5'", exitCode: 64)
        }
        let config = try storage(given, apps: !runtime)
        let directory = try config.appsDirectory()
        let parent = runtime ? config.runtimeInstallers : config.xcodeRoot + "/XcodeDownloads"
        let staging = config.xcodeRoot + "/XcodesCLI"
        for path in [parent, staging, config.tmp] { try StorageTransfer.checkPath(path, below: config.root) }
        let required = Int64(runtime ? 16 : 40) * 1024 * 1024 * 1024
        try StorageTransfer.checkSpace(needed: required, available: freeBytes(config.root), path: config.root)
        if !runtime, directory == config.appMount {
            try StorageTransfer.checkSpace(needed: required, available: freeBytes(directory), path: directory)
        }
        var warning: String?
        if findExecutable("aria2c") == nil {
            let advice = "Without aria2, xcodes keeps the running download on the internal disk in \(cache). To download straight to the SSD: brew install aria2"
            let (free, needed) = (try freeBytes(cache), Int64(16) * 1024 * 1024 * 1024)
            guard free >= needed else {
                throw CommandError("insufficient free space on the internal disk: need \(needed) bytes, have \(free). \(advice)", exitCode: 73)
            }
            warning = advice
        }
        let plan = (warning.map { [$0] } ?? []) + ["Stage xcodes HOME at \(staging) and TMPDIR at \(config.tmp)",
                    "Download \(version) to \(parent)"] + (runtime ? [] : ["Install from the downloaded archive into \(directory)"])
        guard !dryRun else { return plan }
        guard let cli = findExecutable("xcodes") else { throw CommandError("install the xcodes CLI first", exitCode: 69) }
        let target = parent + "/" + UUID().uuidString
        for path in [target, staging, config.tmp] + (runtime ? [] : [directory]) {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        func running() -> Set<String> {
            guard warning != nil else { return [] }
            return Set(((try? fileManager.contentsOfDirectory(atPath: cache)) ?? []).filter { $0.hasPrefix("CFNetworkDownload_") })
        }
        // Say it before a download that can take an hour, not after.
        if let warning { FileHandle.standardError.write(Data((warning + "\n").utf8)) }
        let env = ["HOME": staging, "TMPDIR": config.tmp + "/", "XCODES_DIRECTORY": directory]
        func xcodes(_ arguments: [String]) throws {
            let before = running()
            do { try interactive(cli, arguments, env: env) }
            catch let exit as ExitRequested {
                // Every run downloads to a new folder. rmdir only removes an empty one.
                var left = rmdir(target) == 0 ? [] : ["Its files are in \(target). Delete that folder if you do not need them."]
                // Another app can download at the same time, so name these files and leave them.
                left += running().subtracting(before).sorted()
                    .map { "An unfinished download may remain at \(cache)/\($0). Delete it if no other app is downloading." }
                if left.isEmpty { throw exit }
                throw CommandError((["xcodes stopped with exit code \(exit.code)."] + left).joined(separator: "\n"), exitCode: exit.code)
            }
        }
        try xcodes((runtime ? ["runtimes"] : []) + ["download", version, "--directory", target])
        if runtime { return ["Runtime installer downloaded to \(target)"] }
        guard try storage(given, apps: true) == config else { throw CommandError("storage changed during download") }
        let archives = try StorageTransfer.entries(target).filter { ["xip","aea"].contains(($0 as NSString).pathExtension.lowercased()) }
        guard archives.count == 1, let name = archives.first,
              try StorageTransfer.info(target + "/" + name).map({ $0.st_mode & S_IFMT == S_IFREG }) == true else {
            throw CommandError("expected exactly one regular XIP or AEA archive in \(target)")
        }
        try xcodes(["install", version, "--path", target + "/" + name, "--directory", directory])
        return plan
    }

    private func verifyXcode(_ path: String) throws -> [String] {
        let plist = path + "/Contents/Info.plist"
        guard try StorageTransfer.info(path).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true,
              fileManager.fileExists(atPath: path + "/Contents/Developer"),
              let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: plist)), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "com.apple.dt.Xcode",
              let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let build = info["CFBundleVersion"] as? String, !build.isEmpty else {
            throw CommandError("not a versioned Xcode application: \(path)", exitCode: 78)
        }
        let check = try runner.run("/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "-R=anchor apple and identifier \"com.apple.dt.Xcode\"", path],
            environment: [:], timeoutSeconds: 1800)
        guard check.succeeded else { throw CommandError("Xcode signature verification failed: \(check.stderr)", exitCode: 78) }
        return [version, build]
    }

    public func adopt(_ source: String, config given: StorageConfig, dryRun: Bool,
                      confirmRemoval: ((String) -> Bool)? = nil) throws -> [String] {
        let config = try storage(given, apps: true)
        let path = URL(fileURLWithPath: source).standardizedFileURL.path
        let directory = try config.appsDirectory()
        let dest = directory + "/" + (path as NSString).lastPathComponent
        guard path.hasSuffix(".app"), try StorageTransfer.info(path).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true,
              !PathMatching.isDescendant(directory, of: path), try StorageTransfer.info(dest) == nil else {
            throw CommandError("expected an Xcode.app folder and an unused destination: \(dest)", exitCode: 78)
        }
        try EjectPreparation(runner: runner).requireIdleSessions()
        let unfinished = unfinishedCopies(in: directory, prefix: ".offload-")
        try requireSpace(StorageTransfer.bytes(path), on: config, unfinished: unfinished)
        var plan = ["Copy \(path) to \(dest)", "Verify Apple signature, version and build before publishing"] + unfinished
        guard !dryRun else { return plan }
        let version = try verifyXcode(path)
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let stage = directory + "/.offload-" + UUID().uuidString + ".app"
        try publishCopy(of: path, to: dest, as: stage) {
            guard try verifyXcode(stage) == version, try storage(given, apps: true) == config else {
                throw CommandError("copy verification failed, original retained at \(path)")
            }
        }
        func canTrashOriginal() throws -> Bool {
            guard environment["DEVELOPER_DIR"] == nil else { return false }
            let selected = try runner.run("/usr/bin/xcode-select", arguments: ["-p"], environment: [:])
            let developer = selected.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return selected.succeeded && developer.hasPrefix("/") && !PathMatching.isDescendant(developer, of: path)
                && !PathMatching.same(developer, path)
        }
        if let confirmRemoval, try canTrashOriginal(), confirmRemoval(path) {
            try EjectPreparation(runner: runner).requireIdleSessions()
            guard try canTrashOriginal(), try verifyXcode(path) == version, try verifyXcode(dest) == version else {
                throw CommandError("Xcode changed during adoption, keeping original")
            }
            try fileManager.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            plan.append("Moved original to Trash")
        } else { plan.append("Original retained at \(path)") }
        return plan
    }

    public func importRuntime(_ source: String, config given: StorageConfig, dryRun: Bool) throws -> [String] {
        let path = URL(fileURLWithPath: source).standardizedFileURL.path
        guard let node = try StorageTransfer.info(path) else { throw CommandError("missing runtime: \(path)") }
        let image = path.lowercased().hasSuffix(".dmg") && node.st_mode & S_IFMT == S_IFREG
        guard image || (path.hasSuffix(".simruntime") && node.st_mode & S_IFMT == S_IFDIR) else {
            throw CommandError("supply a regular DMG or a .simruntime directory, without symlinks", exitCode: 64)
        }
        func work() throws -> [String] {
            let config = try storage(given, apps: false)
            let actions = MountActions(runner: runner)
            let folder: String
            if image {
                try StorageTransfer.checkPath(config.runtimeInstallers, below: config.root)
                try actions.runOrThrow(DiskImageTool(runner: runner).infoCommand(imagePath: path))
                folder = config.runtimeInstallers
            } else {
                guard let mount = try ManagedMounts.installed(config: config).first(where: { $0.id == "runtimes" }) else {
                    throw CommandError("install --profile yolo --only runtimes first", exitCode: 78)
                }
                try StorageTransfer.checkPath(mount.mountPoint, below: config.home)
                _ = try actions.verifiedMountedIDs(mounts: [mount])
                folder = mount.mountPoint
            }
            let dest = folder + "/" + (image ? "Runtime.dmg" : (path as NSString).lastPathComponent)
            guard try StorageTransfer.info(dest) == nil, !PathMatching.isDescendant(folder, of: path) else {
                throw CommandError("refusing to overwrite or nest a runtime at \(dest)", exitCode: 78)
            }
            let bytes = try image ? node.st_size : StorageTransfer.bytes(path)
            let unfinished = unfinishedCopies(in: folder, prefix: ".runtime-")
            try requireSpace(bytes, on: config, unfinished: unfinished)
            let plan = ["Copy and verify \(path) at \(dest)", "Keep the original runtime"] + unfinished
            if dryRun { return plan }
            if image { try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            let stage = folder + "/.runtime-" + UUID().uuidString
            try publishCopy(of: path, to: dest, as: stage) {
                if image {
                    guard fileManager.contentsEqual(atPath: path, andPath: stage) else { throw CommandError("runtime DMG copy differs") }
                } else {
                    try StorageTransfer.verify(path, stage)
                }
                guard try storage(given, apps: false) == config else { throw CommandError("storage changed during import") }
            }
            return plan
        }
        if dryRun { return try work() }
        return try MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
    }

    public func run(_ app: String, command: [String], config given: StorageConfig) throws {
        let config = try storage(given, apps: true)
        let directory = try config.appsDirectory()
        let path = URL(fileURLWithPath: app, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)).standardizedFileURL.path
        guard PathMatching.same((path as NSString).deletingLastPathComponent, directory), path.hasSuffix(".app"),
              let name = command.first, let executable = name.hasPrefix("/") ? name : findExecutable(name) else {
            throw CommandError("use xcodes run Xcode.app -- COMMAND [ARGUMENTS]", exitCode: 64)
        }
        _ = try verifyXcode(path)
        try interactive(executable, Array(command.dropFirst()), env: ["DEVELOPER_DIR": path + "/Contents/Developer"])
    }
}
