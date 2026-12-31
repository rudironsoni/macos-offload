import Darwin
import Foundation
import os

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

    /// The tool itself handles authentication.
    private func interactive(_ path: String, _ arguments: [String], env: [String: String]) throws {
        let code = try attached(path, arguments, environment.merging(env) { _, value in value })
        guard code == 0 else { throw ExitRequested(code: code) }
    }

    /// Copy to a hidden name, check the copy, then publish it. A failed copy can hold many
    /// gigabytes, so remove it, or say where it is when the disk no longer lets us.
    private func publishCopy(of source: String, to dest: String, as stage: String, config: StorageConfig, verify: () throws -> Void) throws {
        let folder = (stage as NSString).deletingLastPathComponent
        let device = try StorageTransfer.info(folder)?.st_dev
        do {
            try (saver ?? MountActions(runner: runner)).savingOthers(config) {
                try fileManager.copyItem(atPath: source, toPath: stage)
                try verify()
            }
            try StorageTransfer.renameExclusive(stage, dest)
        } catch {
            // After the disk went away the same path can be an empty folder on this Mac.
            if let node = try? StorageTransfer.info(folder), node.st_dev == device {
                try? StorageTransfer.removeTree(stage, using: fileManager)
                if case .success(nil) = Result(catching: { try StorageTransfer.info(stage) }) { throw error }
            }
            throw CommandError("\((error as? CommandError)?.message ?? error.localizedDescription)\n"
                + "\(Self.leftover) \(stage). Delete it when the disk is back.",
                exitCode: (error as? CommandError)?.exitCode ?? 74)
        }
    }

    private static let leftover = "An unfinished copy may remain at"

    /// Copies that an interrupted run could not remove. Another run may still be writing one.
    private func unfinishedCopies(in folder: String, prefix: String) -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(prefix) }.sorted()
            .map { "Unfinished copy at \(folder)/\($0). Delete it if no other copy is running." }
    }

    /// The unfinished copies can be the reason that the disk is full.
    private func requireSpace(_ bytes: Int64, on config: StorageConfig, and folder: String? = nil, unfinished: [String],
                              freeBytes: (String) throws -> Int64 = SpaceReserve.volumeFreeBytes) throws {
        do {
            for path in [config.root, folder].compactMap({ $0 }) {
                try StorageTransfer.checkSpace(needed: bytes, available: freeBytes(path), path: path)
            }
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

    /// What Apple's own download command gets: the runtimes that came with Xcode 16 and later, by version
    /// or by build number, such as "iOS 27.2" or "iOS 24B8117". Nil for an older one, a beta name or no platform.
    struct AppleRuntime: Equatable {
        let platform: String, number: String, isBuild: Bool

        init?(_ version: String) {
            let first = ["iOS": 18, "tvOS": 18, "watchOS": 11, "visionOS": 2]
            let words = version.split(separator: " ").map(String.init)
            guard words.count == 2, let platform = first.keys.first(where: { $0.lowercased() == words[0].lowercased() }) else { return nil }
            isBuild = words[1].wholeMatch(of: /[0-9]{2}[A-Z][0-9]+[a-z]?/) != nil
            if isBuild {
                guard Self.major(words[1]) >= 22 else { return nil }
            } else {
                let parts = words[1].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
                guard let major = parts.first ?? nil, !parts.contains(nil), major >= first[platform] ?? .max else { return nil }
            }
            (self.platform, number) = (platform, words[1])
        }

        /// From 26 on Apple has two downloads of a runtime, and without this it answers "not available".
        var variant: [String] { Self.major(number) >= (isBuild ? 23 : 26) ? ["-architectureVariant", "arm64"] : [] }

        /// The leading number of 27.2 or 24B8117. All platforms of one year share the one of the build.
        private static func major(_ number: String) -> Int { Int(number.prefix(while: \.isNumber)) ?? 0 }
    }

    /// The build to ask Apple for. Nil when its list cannot be read or does not have this version.
    private func normalBuild(_ wanted: AppleRuntime) -> String? {
        if wanted.isBuild { return wanted.number }
        guard let list = try? runner.run("/usr/bin/curl", arguments: ["-fsSL", "--max-time", "60", AppleRuntimeList.address],
                                         environment: [:], timeoutSeconds: 70), list.succeeded else { return nil }
        return (try? AppleRuntimeList(list.stdout))?.normalBuild(platform: wanted.platform, version: wanted.number)
    }

    /// The builds that macOS installed for a single device. The normal runtime is "iOS-27-2", and the name of
    /// such a one goes on with the device. Empty when macOS does not answer.
    private func singleDeviceBuilds(_ developer: String) -> Set<String> {
        guard let result = try? runner.run("/usr/bin/xcrun", arguments: ["simctl", "runtime", "list", "-j"],
                                           environment: ["DEVELOPER_DIR": developer], timeoutSeconds: 60), result.succeeded,
              let all = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: [String: Any]] else { return [] }
        return Set(all.values.compactMap { runtime in
            guard let name = (runtime["runtimeIdentifier"] as? String)?.split(separator: ".").last,
                  name.wholeMatch(of: /[A-Za-z]+(-[0-9]+)+/) == nil else { return nil }
            return runtime["build"] as? String
        })
    }

    /// The path below `folder` of the image that Apple's tool exported: the file itself, or since Xcode 26
    /// the only one in an `.exportedBundle`. Nil when there is none, or more than one.
    private func exportedImage(_ name: String, in folder: String) throws -> String? {
        func isImage(_ path: String) throws -> Bool {
            try path.lowercased().hasSuffix(".dmg") && StorageTransfer.info(folder + "/" + path).map { $0.st_mode & S_IFMT == S_IFREG } == true
        }
        if try isImage(name) { return name }
        guard name.hasSuffix(".exportedBundle"), try StorageTransfer.info(folder + "/" + name).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true else { return nil }
        // subpaths does not follow links.
        let images = try fileManager.subpathsOfDirectory(atPath: folder + "/" + name).map { name + "/" + $0 }.filter(isImage)
        return images.count == 1 ? images[0] : nil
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
        let apple = runtime ? AppleRuntime(version) : nil
        // Found before the plan is shown, so that a dry run stops where the real run stops.
        let developer = apple == nil ? nil : developerFolder(config)
        if apple != nil, developer == nil { throw LocalXcode.notFound }
        let target = parent + "/" + UUID().uuidString
        let build = apple.flatMap(normalBuild)
        let xcodebuild = apple.map { ["-downloadPlatform", $0.platform, "-exportPath", target, "-buildVersion", build ?? $0.number] + $0.variant } ?? []
        var warning: String?
        if apple == nil, findExecutable("aria2c") == nil {
            warning = "Without aria2, xcodes keeps the running download on the internal disk in \(cache). To download straight to the SSD: brew install aria2"
        }
        var notes: [String] = warning.map { [$0] } ?? []
        if runtime { notes.append("Xcode may also install the runtime on this Mac, which needs space on the internal disk.") }
        if !notes.isEmpty {
            let (free, needed) = (try freeBytes(cache), Int64(16) * 1024 * 1024 * 1024)
            guard free >= needed else {
                throw CommandError("insufficient free space on the internal disk: need \(needed) bytes, have \(free). \(notes.joined(separator: " "))", exitCode: 73)
            }
        }
        let tool = apple == nil ? "Stage xcodes HOME at \(staging) and TMPDIR at \(config.tmp)"
            : "Run /usr/bin/xcodebuild \(xcodebuild.map(\.shellQuoted).joined(separator: " ")) with TMPDIR at \(config.tmp) and the Xcode at \(developer ?? "")"
        let plan = notes + [tool,
                    "Download \(version) to \(parent)"] + (runtime ? [] : ["Install from the downloaded archive into \(directory)"])
        guard !dryRun else { return plan }
        guard let cli = apple == nil ? findExecutable("xcodes") : "/usr/bin/xcodebuild" else {
            throw CommandError("install the xcodes CLI first", exitCode: 69)
        }
        for path in [target, config.tmp] + (apple == nil ? [staging] : []) + (runtime ? [] : [directory]) {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        func running() -> Set<String> {
            guard warning != nil else { return [] }
            return Set(((try? fileManager.contentsOfDirectory(atPath: cache)) ?? []).filter { $0.hasPrefix("CFNetworkDownload_") })
        }
        // Say it before a download that can take an hour, not after.
        notes.forEach { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        // Apple's tool keeps the real home, where its sign-in is.
        let env = apple == nil ? ["HOME": staging, "TMPDIR": config.tmp + "/", "XCODES_DIRECTORY": directory]
            : ["TMPDIR": config.tmp + "/", "DEVELOPER_DIR": developer ?? ""]
        func start(_ arguments: [String]) throws {
            let before = running()
            do { try interactive(cli, arguments, env: env) }
            catch let exit as ExitRequested {
                // Apple's tool also ends with this after a complete export, when the runtime is on this Mac already.
                if apple != nil, exit.code == 70, hasWholeImages(target) { return }
                // Every run downloads to a new folder. rmdir only removes an empty one.
                var left = rmdir(target) == 0 ? [] : ["Its files are in \(target). Delete that folder if you do not need them."]
                // Another app can download at the same time, so name these files and leave them.
                left += running().subtracting(before).sorted()
                    .map { "An unfinished download may remain at \(cache)/\($0). Delete it if no other app is downloading." }
                if left.isEmpty { throw exit }
                throw CommandError((["\((cli as NSString).lastPathComponent) stopped with exit code \(exit.code)."] + left).joined(separator: "\n"), exitCode: exit.code)
            }
        }
        try start(apple == nil ? (runtime ? ["runtimes"] : []) + ["download", version, "--directory", target] : xcodebuild)
        if runtime {
            return try runtimeResult(target, version, config, apple: apple, build: build, developer: developer ?? "") + notes.suffix(1)
        }
        guard try storage(given, apps: true) == config else { throw CommandError("storage changed during download") }
        let archives = try StorageTransfer.entries(target).filter { ["xip","aea"].contains(($0 as NSString).pathExtension.lowercased()) }
        guard archives.count == 1, let name = archives.first,
              try StorageTransfer.info(target + "/" + name).map({ $0.st_mode & S_IFMT == S_IFREG }) == true else {
            throw CommandError("expected exactly one regular XIP or AEA archive in \(target)")
        }
        let before = LocalXcode.find(in: directory)
        try start(["install", version, "--path", target + "/" + name, "--directory", directory])
        let new = LocalXcode.find(in: directory).filter { !before.contains($0) }.map { ($0 as NSString).lastPathComponent }
        return plan + lastSteps(new, config)
    }

    /// An image that was not written to its end cannot be read.
    private func hasWholeImages(_ folder: String) -> Bool {
        guard let images = try? StorageTransfer.entries(folder).compactMap({ try exportedImage($0, in: folder) }), !images.isEmpty else { return false }
        let disk = DiskImageTool(runner: runner)
        return images.allSatisfy { (try? MountActions(runner: runner).runOrThrow(disk.infoCommand(imagePath: folder + "/" + $0))) != nil }
    }

    /// The build number that Apple's tool writes next to an image.
    private static func exportedBuild(_ image: String, in folder: String) -> String? {
        guard let bundle = image.split(separator: "/").first,
              let data = FileManager.default.contents(atPath: "\(folder)/\(bundle)/ExportedMetadata.plist"),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return (info["MobileAssetProperties"] as? [String: Any])?["Build"] as? String
    }

    /// The next steps for a downloaded runtime. Without an installer that this tool knows there are none.
    private func runtimeResult(_ target: String, _ version: String, _ config: StorageConfig, apple: AppleRuntime?, build: String?,
                               developer: String) throws -> [String] {
        let files = try StorageTransfer.entries(target).sorted()
        let found = try files.map { ($0, try exportedImage($0, in: target)) }
        var images = found.compactMap(\.1)
        let others = found.filter { $0.1 == nil }.map(\.0)
        guard !images.isEmpty else {
            var found = "The folder is empty and was removed."
            if files.isEmpty { rmdir(target) } else {
                found = "It wrote \(files.joined(separator: ", ")), which this tool cannot import. Delete the folder if you do not need it."
            }
            throw CommandError("the download of \(version) ended, but there is no installer (.dmg) in \(target). \(found) "
                + "Look in Xcode > Settings > Components: the runtime can be installed on this Mac already, or you can install it there.", exitCode: 65)
        }
        let prefix = LocalXcode.commandPrefix(config: config, runner: runner, environment: environment, places: places)
        var unwanted: [String] = []
        if let apple {
            // Apple's tool also installs what it exports, so macOS knows which runtime each one is.
            let single = build == nil ? singleDeviceBuilds(developer) : []
            let wrong = images.filter { image in
                Self.exportedBuild(image, in: target).map { build == nil ? single.contains($0) : $0 != build } ?? false
            }
            images.removeAll(where: wrong.contains)
            unwanted = wrong.map { "Not what you asked for: \(target)/\($0). Delete it if you do not need it." }
            if images.isEmpty {
                throw CommandError((["Apple's command did not download the normal runtime of \(version)."] + unwanted
                    + ["Ask for the normal one by its build number: macos-offload xcodes runtime-download '\(apple.platform) BUILD'"])
                    .joined(separator: "\n"), exitCode: 65)
            }
        }
        var lines: [String] = ["Runtime installer downloaded to \(target)"]
        for name in images {
            if let build = Self.exportedBuild(name, in: target) { lines.append(apple?.isBuild == true ? "This is \(version)" : "This is \(version), build \(build)") }
            let path = (target + "/" + name).shellQuoted
            lines.append("To use it from the SSD: " + (try visibleSteps(target + "/" + name, config)))
            lines.append("To install it on the internal disk: \(prefix)xcodebuild -importPlatform \(path)")
        }
        if !others.isEmpty { lines.append("Also written there, and not an installer that this tool can import: " + others.joined(separator: ", ")) }
        return lines + unwanted + internalRuntimes(config)
    }

    /// Printed, never run: the first launch can ask for an administrator, and a delete is final.
    private func lastSteps(_ apps: [String], _ config: StorageConfig) -> [String] {
        var lines: [String] = []
        for app in apps {
            let run = "  " + Self.runCommand(app, config)
            lines.append("Last steps, with the SSD connected. The first can ask for your password, the second shows the simulator runtimes:")
            lines += [run + "xcodebuild -runFirstLaunch", run + "xcrun simctl runtime list"]
        }
        lines += internalRuntimes(config)
        if let notice = selectionNotice(config) { lines.append(notice) }
        return lines
    }

    private func internalRuntimes(_ config: StorageConfig) -> [String] {
        let prefix = LocalXcode.commandPrefix(config: config, runner: runner, environment: environment, places: places)
        let delete = prefix + "xcrun simctl runtime delete ID"
        return ["Simulator runtimes that macOS installed use space on this Mac. To free it, find the ID, check what a delete would remove, and then delete it for good:",
                "  \(prefix)xcrun simctl runtime list", "  \(delete) --dry-run", "  \(delete)",
                "An installer on the SSD can put it back: \(prefix)xcodebuild -importPlatform FILE.dmg"]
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
                      confirmRemoval: ((String) -> Bool)? = nil,
                      freeBytes: (String) throws -> Int64 = SpaceReserve.volumeFreeBytes) throws -> [String] {
        let config = try storage(given, apps: true)
        let path = URL(fileURLWithPath: source).standardizedFileURL.path
        let directory = try config.appsDirectory()
        let dest = directory + "/" + (path as NSString).lastPathComponent
        guard path.hasSuffix(".app"), try StorageTransfer.info(path).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true,
              !PathMatching.isDescendant(directory, of: path), !PathMatching.same(path, dest) else {
            throw CommandError("expected an Xcode.app folder outside \(directory)", exitCode: 78)
        }
        let copied = try StorageTransfer.info(dest) != nil
        try EjectPreparation(runner: runner).requireIdleSessions()
        let unfinished = unfinishedCopies(in: directory, prefix: ".offload-")
        if !copied { try requireSpace(StorageTransfer.bytes(path), on: config, unfinished: unfinished, freeBytes: freeBytes) }
        var plan = (copied ? ["Use the copy that is already at \(dest)", "Verify its Apple signature, version and build"]
            : ["Copy \(path) to \(dest)", "Verify Apple signature, version and build before publishing"]) + unfinished
        guard !dryRun else { return plan }
        let version = try verifyXcode(path)
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        if copied {
            guard try verifyXcode(dest) == version else {
                throw CommandError("another version of Xcode is at \(dest). Rename or remove it first. The original stays at \(path)", exitCode: 78)
            }
        } else {
            let stage = directory + "/.offload-" + UUID().uuidString + ".app"
            try publishCopy(of: path, to: dest, as: stage, config: config) {
                guard try verifyXcode(stage) == version, try storage(given, apps: true) == config else {
                    throw CommandError("copy verification failed, original retained at \(path)")
                }
            }
        }
        /// What stops the original from going, and the command that helps. Nil when nothing does.
        func obstacle() throws -> (reason: String, step: String?)? {
            guard environment["DEVELOPER_DIR"] == nil else { return ("DEVELOPER_DIR is set", "unset DEVELOPER_DIR") }
            let selected = try runner.run("/usr/bin/xcode-select", arguments: ["-p"], environment: [:])
            let developer = selected.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard selected.succeeded, developer.hasPrefix("/") else { return ("xcode-select does not say which Xcode is in use", Self.recovery) }
            return PathMatching.isDescendant(developer, of: path) || PathMatching.same(developer, path)
                ? ("xcode-select uses it", Self.recovery) : nil
        }
        var last: [String] = []
        let kept = try obstacle() ?? ("its removal was not confirmed", nil)
        if let confirmRemoval, try obstacle() == nil, confirmRemoval(path) {
            try EjectPreparation(runner: runner).requireIdleSessions()
            guard try obstacle() == nil, try verifyXcode(path) == version, try verifyXcode(dest) == version else {
                throw CommandError("Xcode changed during adoption, keeping original")
            }
            try fileManager.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            plan.append("Moved original to Trash")
            last = ["Then start the copy, build and run a simulator. Empty the Trash only when that works. That frees the space."]
        } else {
            plan.append("Original retained at \(path), because \(kept.reason)")
            plan.append("To free its space: " + (kept.step.map { $0 + ", then " } ?? "")
                + "macos-offload xcodes adopt \(path.shellQuoted) in a terminal")
        }
        return plan + lastSteps([(dest as NSString).lastPathComponent], config) + last
    }

    public func importRuntime(_ source: String, config given: StorageConfig, dryRun: Bool) throws -> [String] {
        var path = URL(fileURLWithPath: source).standardizedFileURL.path
        if path.hasSuffix(".exportedBundle"), try StorageTransfer.info(path) != nil {
            let folder = (path as NSString).deletingLastPathComponent
            guard let image = try exportedImage((path as NSString).lastPathComponent, in: folder) else {
                throw CommandError("expected exactly one installer (.dmg) in \(path)", exitCode: 64)
            }
            path = folder + "/" + image
        }
        var usable: [String] = []
        let done = try importRuntime(at: path, config: given, dryRun: dryRun, usable: &usable)
        // Without the lock: this takes minutes, and the agent and an eject need it.
        return done + usable.compactMap { prepareFirstStart($0, config: given) }
    }

    /// macOS makes a library cache for a new runtime. While it has none, every program of a simulator loads
    /// its libraries one by one, and the first start takes several times as long.
    /// Since Xcode 27 a runtime comes with its cache, and the tool that makes one does nothing.
    /// Returns what the user has to know, which is nothing when it worked.
    private func prepareFirstStart(_ runtime: String, config: StorageConfig) -> String? {
        let caches = runtime + "/Contents/Resources/RuntimeRoot/System/Library/Caches/com.apple.dyld"
        if let files = try? fileManager.contentsOfDirectory(atPath: caches),
           files.contains(where: { $0.hasPrefix("dyld_sim_shared_cache_") }) { return nil }
        let name = ((runtime as NSString).lastPathComponent as NSString).deletingPathExtension
        let slow = "It works, but its first start can take many minutes."
        guard let identifier = NSDictionary(contentsOfFile: runtime + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String else {
            return "macOS could not prepare \(name): it has no identifier. \(slow)"
        }
        guard let developer = LocalXcode.developerFolder(config: config, runner: runner, environment: environment, places: places) else {
            return "macOS could not prepare \(name), because that needs an Xcode. \(slow)"
        }
        onStep?("macOS prepares \(name) for its first start. This can take minutes")
        do {
            let result = try runner.run("/usr/bin/xcrun", arguments: ["simctl", "runtime", "dyld_shared_cache", "update", identifier],
                                        environment: ["DEVELOPER_DIR": developer], timeoutSeconds: 1800)
            guard !result.succeeded else { return nil }
            let reason = result.stderr.split(separator: "\n").first.map { $0.trimmingCharacters(in: ["."]) } ?? "exit code \(result.exitCode)"
            return "macOS could not prepare \(name): \(reason). \(slow)"
        } catch {
            return "macOS could not prepare \(name): \((error as? CommandError)?.message ?? error.localizedDescription). \(slow)"
        }
    }

    /// `usable` gets the runtimes that a simulator can start with now.
    private func importRuntime(at path: String, config given: StorageConfig, dryRun: Bool, usable: inout [String]) throws -> [String] {
        guard let node = try StorageTransfer.info(path) else { throw CommandError("missing runtime: \(path)") }
        let image = path.lowercased().hasSuffix(".dmg") && node.st_mode & S_IFMT == S_IFREG
        guard image || (path.hasSuffix(".simruntime") && node.st_mode & S_IFMT == S_IFDIR) else {
            throw CommandError("supply a regular DMG, the .exportedBundle that Xcode downloads or a .simruntime directory, without symlinks", exitCode: 64)
        }
        if !image, let part = try StorageTransfer.unreadable(path) {
            throw CommandError("macOS does not let you read \(part), so this folder cannot be copied completely. "
                + "Use Apple's installer instead, where every part can be read: macos-offload xcodes runtime-import /path/to/Runtime.dmg", exitCode: 78)
        }
        func work() throws -> [String] {
            let config = try storage(given, apps: false)
            let actions = saver ?? MountActions(runner: runner)
            if image, let mount = try ManagedMounts.installed(config: config).first(where: { $0.id == "runtimes" }) {
                return try unpackRuntimes(from: path, into: mount, given: given, config: config, dryRun: dryRun, usable: &usable)
            }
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
            let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
            let isInstalled = try saved.map { try Components.installedIDs(saved: $0).contains("runtime-image") } ?? false
            let options = try isInstalled ? "" : actions.runtimeSwap(config).options
            let install = "macos-offload mounts install --profile yolo --only runtime-image" + options + (saved == nil ? " --load" : "")
            if image, let stored = try StorageTransfer.info(dest) {
                guard stored.st_dev != node.st_dev || stored.st_ino != node.st_ino else {
                    throw CommandError("this runtime image is already in place at \(dest). There is nothing to import."
                        + (isInstalled ? "" : "\nTo use it: " + install), exitCode: 78)
                }
                throw CommandError(try replaceSteps(dest, source: path, config: config), exitCode: 78)
            }
            guard try StorageTransfer.info(dest) == nil, !PathMatching.isDescendant(folder, of: path) else {
                throw CommandError("refusing to overwrite or nest a runtime at \(dest)", exitCode: 78)
            }
            let bytes = try image ? node.st_size : StorageTransfer.bytes(path)
            let unfinished = unfinishedCopies(in: folder, prefix: ".runtime-")
            // Within one APFS volume the copy is a clone, which takes no space.
            let clone = try image && StorageTransfer.info(config.root)?.st_dev == node.st_dev
            if !clone { try requireSpace(bytes, on: config, unfinished: unfinished) }
            let plan = ["\(clone ? "Clone" : "Copy") and verify \(path) at \(dest)", "Keep the original runtime"] + unfinished
                + (image ? ["To use it: " + install, "Only simctl sees it there. For Xcode and xcodebuild too: " + (try visibleSteps(path, config))] : [])
                + ["Experimental: not tested with a real Apple runtime"]
            if dryRun { return plan }
            if image { try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            if let shown = try ManagedMounts.installed(config: config).first(where: { !image && $0.id == "runtimes" }) {
                actions.markRuntimesUnseen(shown, config: config)
            }
            let stage = folder + "/.runtime-" + UUID().uuidString
            try publishCopy(of: path, to: dest, as: stage, config: config) {
                if image {
                    guard fileManager.contentsEqual(atPath: path, andPath: stage) else { throw CommandError("runtime DMG copy differs") }
                } else {
                    try StorageTransfer.verify(path, stage)
                }
                guard try storage(given, apps: false) == config else { throw CommandError("storage changed during import") }
            }
            return plan + (image ? [] : showToService([dest], config, usable: &usable)) + internalRuntimes(config)
        }
        if dryRun { return try work() }
        return try MountLifecycleFiles.withLock(config: given, fileManager: fileManager, operation: work)
    }

    /// The way to a runtime on the SSD that Xcode sees too.
    private func visibleSteps(_ image: String, _ config: StorageConfig) throws -> String {
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
        let ids = try saved.map { try Components.installedIDs(saved: $0) } ?? []
        let swap = try MountActions(runner: runner).runtimeSwap(config)
        let place = swap.options.replacingOccurrences(of: " --load", with: "")
        let install = "macos-offload mounts install --profile yolo --only runtimes" + swap.options + (saved == nil ? " --load" : "")
        return ((ids.contains("runtimes") ? [] : swap.first + [install])
            + ["macos-offload xcodes runtime-import \(image.shellQuoted)\(place)"]
            + (ids.contains("runtimes") ? [] : swap.last)).joined(separator: ", then ")
    }

    /// Measured on macOS 26 and 27: Xcode 26 asks its own list of installed platforms, which has only
    /// what macOS installed. Without the runtime of its SDK there it hides every simulator and refuses to build for any.
    static let xcode26Limit = "With Xcode 27 or later you can choose the simulators of these runtimes. Xcode 26 shows no simulator "
        + "and does not build for one unless the runtime of its own iOS version is also installed on this Mac."

    /// Copies the runtimes out of Apple's image into the sparsebundle in the folder where macOS
    /// itself looks for them, so Xcode finds them too.
    private func unpackRuntimes(from image: String, into mount: ManagedMount, given: StorageConfig, config: StorageConfig, dryRun: Bool,
                                usable: inout [String]) throws -> [String] {
        let folder = mount.mountPoint
        let actions = saver ?? MountActions(runner: runner)
        func requireReady() throws {
            try StorageTransfer.checkPath(folder, below: config.home)
            _ = try actions.verifiedMountedIDs(mounts: [mount])
        }
        try requireReady()
        try actions.runOrThrow(DiskImageTool(runner: runner).infoCommand(imagePath: image))
        let unfinished = unfinishedCopies(in: folder, prefix: ".runtime-")
        let plan = ["Copy and verify the runtimes in \(image) at \(folder)", "Keep \(image). When the runtime works, you can delete it to free its space on the disk.",
                    Self.xcode26Limit] + unfinished
            + ["The copy can take 20 minutes or more.",
               "Experimental: in one of 14 tests with Xcode 27 the folder of the runtimes stayed after the SSD was pulled"]
        // Unpacked it only gets larger.
        try requireSpace(StorageTransfer.info(image)?.st_size ?? 0, on: config, and: folder, unfinished: unfinished, freeBytes: freeBytes)
        if dryRun {
            return plan + ["Not checked yet: which runtimes the installer has, whether they are already there, and the space for them, "
                + "which is about twice the size of the installer"]
        }
        let (copied, skipped) = try withOpenImage(image) { opened -> ([String], [String]) in
            let source = opened + "/Library/Developer/CoreSimulator/Profiles/Runtimes"
            try StorageTransfer.checkPath(source, below: opened)
            let names = try StorageTransfer.info(source) == nil ? [] : StorageTransfer.entries(source).filter { $0.hasSuffix(".simruntime") }.sorted()
            guard !names.isEmpty else { throw CommandError("there is no simulator runtime in \(image)", exitCode: 78) }
            let missing = try names.filter { try StorageTransfer.info(folder + "/" + $0) == nil }
            let there = names.filter { !missing.contains($0) }
            for name in there where Self.build(source + "/" + name) != Self.build(folder + "/" + name) {
                throw CommandError("another build of \(name) is already there: \(Self.build(folder + "/" + name) ?? "unknown"), and the installer has "
                    + "\(Self.build(source + "/" + name) ?? "unknown"). To replace it, shut down the simulators, delete \(folder)/\(name) and run this again.", exitCode: 78)
            }
            guard !missing.isEmpty else {
                throw CommandError("already at \(folder): \(names.joined(separator: ", ")). There is nothing to import.", exitCode: 78)
            }
            let bytes = try missing.reduce(Int64(0)) { try $0 + StorageTransfer.bytes(source + "/" + $1) }
            // A runtime has very many small files, and each one takes whole blocks and an entry.
            // A full SSD would also stop the writes to the other images on it.
            try requireSpace(bytes + bytes / 20 + 64 << 20, on: config, and: folder, unfinished: unfinished, freeBytes: freeBytes)
            actions.markRuntimesUnseen(mount, config: config)
            for name in missing {
                let stage = folder + "/.runtime-" + UUID().uuidString
                try publishCopy(of: source + "/" + name, to: folder + "/" + name, as: stage, config: config) {
                    try StorageTransfer.verify(source + "/" + name, stage)
                    guard try storage(given, apps: false) == config else { throw CommandError("storage changed during import") }
                    try requireReady()
                }
            }
            return (missing, there)
        }
        return plan + copied.map { "Copied \($0)" } + skipped.map { "Already there: \($0)" }
            + showToService(copied.map { folder + "/" + $0 }, config, usable: &usable) + internalRuntimes(config)
    }

    /// What the user has to do before a new runtime works. Nothing in most cases.
    private func showToService(_ runtimes: [String], _ config: StorageConfig, usable: inout [String]) -> [String] {
        let actions = saver ?? MountActions(runner: runner)
        guard !actions.showRuntimesToService(config) else {
            // The service looks only in the home of the real user.
            if PathMatching.same(config.home, actions.serviceHome) { usable = runtimes }
            return []
        }
        return ["No simulator starts with the new runtime yet, because a simulator or a build is running. Shut down the simulators. It works within a minute after that."]
    }

    /// A beta and the final version of a runtime have the same name.
    private static func build(_ runtime: String) -> String? {
        let file = runtime + "/Contents/Resources/RuntimeRoot/System/Library/CoreServices/SystemVersion.plist"
        guard let data = FileManager.default.contents(atPath: file),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return info["ProductBuildVersion"] as? String
    }

    static func stopped(_ signal: Int32, after error: Error) -> CommandError {
        let lines = ((error as? CommandError)?.message ?? "").split(separator: "\n").filter { $0.hasPrefix(leftover) }
        return CommandError((["stopped, the import is not complete. Run it again to go on."] + lines).joined(separator: "\n"), exitCode: 128 + signal)
    }

    /// Shows Apple's image in a private folder, read-only and with every file readable, only while
    /// `work` runs. A runtime has folders that belong to macOS and that nobody else can read.
    private func withOpenImage<T>(_ given: String, _ work: (String) throws -> T) throws -> T {
        // macOS lists an open image by its real path, also when a folder above it is a link.
        guard let real = realpath(given, nil) else { throw CommandError("cannot find \(given)", exitCode: 66) }
        let image = String(cString: real)
        free(real)
        let images = DiskImageTool(runner: runner)
        let state = MountStateFactory.matching(runner)
        let release = ImageReleaseFactory.matching(runner, state: state, images: images)
        let ours = "macos-offload-runtime-"
        @Sendable func close(_ attachment: DiskImageAttachment, force: Bool) throws {
            guard let device = attachment.wholeDisk else { throw CommandError("cannot find the device of \(image)", exitCode: 70) }
            do { try release.release(attachment, device: device, force: force) } catch where !force {
                // Nothing can be lost in a read-only image, and after an unplug only force works.
                try release.release(attachment, device: device, force: true)
            }
            attachment.mountPoints.forEach { rmdir($0) }
        }
        /// macOS takes an image down in steps, and lists it without a volume or a device meanwhile.
        @Sendable func settled() throws -> [DiskImageAttachment] {
            let deadline = ContinuousClock.now + .seconds(5)
            while true {
                let open = try state.attachments().attachments(of: image)
                if open.allSatisfy({ !$0.mountPoints.isEmpty }) || ContinuousClock.now >= deadline { return open }
                usleep(20_000)
            }
        }
        for open in try settled() {
            // Only an import that was stopped leaves one of these, and no other import runs now.
            guard !open.mountPoints.isEmpty, open.mountPoints.allSatisfy({ ($0 as NSString).lastPathComponent.hasPrefix(ours) }) else {
                throw CommandError("\(image) is already open. Eject it\(open.mountPoints.isEmpty ? "" : " in Finder or") with: diskutil eject \(open.wholeDisk ?? "DISK")", exitCode: 75)
            }
            try close(open, force: false)
        }
        let folder = fileManager.temporaryDirectory.path + "/" + ours + UUID().uuidString
        try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { rmdir(folder) }
        // The end of the work waits for a signal that is closing the image already.
        let closing = NSLock()
        @Sendable func shut(force: Bool) {
            closing.lock()
            defer { closing.unlock() }
            do {
                for open in try state.attachments().attachments(of: image) where open.wholeDisk != nil { try close(open, force: force) }
                guard try settled().isEmpty, try state.mounts().entry(at: folder) == nil else { throw CommandError("still open") }
            } catch {
                FileHandle.standardError.write(Data("Warning: \(image) is still open. Eject it before you disconnect the disk.\n".utf8))
            }
        }
        // Closing the image ends the copy with an error, and that error path removes what is unfinished.
        let stop = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let signals = [SIGINT, SIGTERM, SIGHUP].compactMap { number -> DispatchSourceSignal? in
            // A caller such as nohup may have ignored it on purpose.
            if unsafeBitCast(signal(number, SIG_IGN), to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self) { return nil }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                let isFirst = stop.withLock { old in
                    defer { old = old ?? number }
                    return old == nil
                }
                if isFirst { FileHandle.standardError.write(Data("Stopping. The installer is being closed.\n".utf8)) }
                shut(force: true)
            }
            source.resume()
            return source
        }
        defer {
            for source in signals {
                source.cancel()
                signal(Int32(source.handle), SIG_DFL)
            }
        }
        // Runs before the signals end the program again, so a second Ctrl-C cannot leave the image open.
        defer { shut(force: false) }
        func requireRunning(after error: Error = CommandError("")) throws {
            if let number = stop.withLock({ $0 }) { throw Self.stopped(number, after: error) }
        }
        do {
            try images.attach(imagePath: image, mountPoint: folder, readOnly: true, owners: false) {
                try requireRunning()
                return try state.attachments().contains(imagePath: image, mountedAt: folder)
            }
            try requireRunning()
            return try work(folder)
        } catch {
            try requireRunning(after: error)
            throw error
        }
    }

    /// One read-only image can be in use. Its replacement is never automatic.
    private func replaceSteps(_ dest: String, source: String, config: StorageConfig) throws -> String {
        let swap = try MountActions(runner: runner).runtimeSwap(config)
        let place = swap.options.replacingOccurrences(of: " --load", with: "")
        let steps = swap.first + ["rm \(dest.shellQuoted)", "macos-offload xcodes runtime-import \(source.shellQuoted)\(place)",
                                  "macos-offload mounts install --profile yolo --only runtime-image\(swap.options)"] + swap.last
        return "a runtime image is already at \(dest). To replace it, run these one after the other:\n"
            + steps.map { "  " + $0 }.joined(separator: "\n")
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
