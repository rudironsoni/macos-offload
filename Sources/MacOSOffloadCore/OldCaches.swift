import Darwin
import Foundation

/// Space in use on this Mac, not the length of the files. A virtual disk can be far longer.
enum DiskUsage {
    /// With `clonesOnce`, blocks that files share as APFS clones also count once.
    /// With a deadline the sum can be too small.
    static func bytes(_ path: String, clonesOnce: Bool = false, until deadline: ContinuousClock.Instant? = nil) -> Int64 {
        measure(path, clonesOnce: clonesOnce, until: deadline).bytes
    }

    struct Size {
        var bytes: Int64 = 0
        /// Some file has more than one name (hard links).
        var severalNames = false
        /// False when the deadline came first.
        var isComplete = true
        var text: String { (isComplete ? "" : "more than ") + DiskUsage.text(bytes) }
    }

    static func measure(_ path: String, clonesOnce: Bool = false, until deadline: ContinuousClock.Instant? = nil) -> Size {
        var size = Size()
        guard let root = strdup(path) else { return size }
        defer { free(root) }
        var paths: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let walk = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return size }
        defer { fts_close(walk) }
        var links: Set<FileID> = []
        var clones: Set<UInt64> = []
        while let entry = fts_read(walk) {
            if let deadline, ContinuousClock.now >= deadline {
                size.isComplete = false
                break
            }
            let kind = Int32(entry.pointee.fts_info)
            guard [FTS_F, FTS_D, FTS_SL, FTS_DEFAULT].contains(kind), let node = entry.pointee.fts_statp?.pointee else { continue }
            // A file with several names uses its blocks once.
            if kind != FTS_D, node.st_nlink > 1 {
                size.severalNames = true
                guard links.insert(FileID(node)).inserted else { continue }
            }
            if clonesOnce, kind == FTS_F, let clone = clone(entry.pointee.fts_accpath), !clones.insert(clone.id).inserted {
                size.bytes += clone.ownBytes
            } else { size.bytes += Int64(node.st_blocks) * 512 }
        }
        return size
    }

    /// What a file and its clones have in common, and the bytes that only this one uses.
    private static func clone(_ path: UnsafePointer<CChar>) -> (id: UInt64, ownBytes: Int64)? {
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID)
        var answer = [UInt8](repeating: 0, count: 20)
        let options = UInt32(FSOPT_ATTR_CMN_EXTENDED) | UInt32(FSOPT_NOFOLLOW)
        guard getattrlist(path, &wanted, &answer, answer.count, options) == 0 else { return nil }
        // A 4 byte length, then the two numbers.
        return answer.withUnsafeBytes { bytes -> (id: UInt64, ownBytes: Int64)? in
            guard bytes.loadUnaligned(as: UInt32.self) == 20 else { return nil }
            let own = bytes.loadUnaligned(fromByteOffset: 4, as: Int64.self)
            let id = bytes.loadUnaligned(fromByteOffset: 12, as: UInt64.self)
            return id == 0 ? nil : (id: id, ownBytes: own)
        }
    }

    static func text(_ bytes: Int64) -> String {
        bytes < 1_000_000 ? "0 MB" : bytes < 1_000_000_000 ? "\(bytes / 1_000_000) MB" : String(format: "%.1f GB", Double(bytes) / 1e9)
    }
}

/// The same for every name of a file.
struct FileID: Hashable {
    let device: dev_t
    let inode: ino_t
    init(_ node: stat) { device = node.st_dev; inode = node.st_ino }
}

/// What tools left in their usual folders before their storage moved. Every tool downloads or
/// builds it again.
struct OldCaches {
    struct Folder: Equatable {
        let id: String
        let path: String
        let bytes: Int64
        /// uv and bun put clones of their files into projects, which keep the blocks.
        var isShared: Bool { ["uv", "bun"].contains(id) }
        var note: String { isShared ? ", can free less because projects can share its files" : "" }
        var name: String { "\(id) cache at \(path) (\(DiskUsage.text(bytes))\(note))" }
    }

    static func total(_ folders: [Folder]) -> String {
        let size = DiskUsage.text(folders.reduce(Int64(0)) { $0 + $1.bytes })
        return folders.contains(where: \.isShared) ? "up to " + size : size
    }

    let config: StorageConfig
    var actions = MountActions()
    var environment = ProcessInfo.processInfo.environment

    /// Fixed places below the home. A folder that the user chose elsewhere is never looked at.
    static let folders = [
        ("homebrew", "Library/Caches/Homebrew"), ("cargo", ".cargo/registry"), ("cargo", ".cargo/git"), ("uv", ".cache/uv"),
        ("go", "Library/Caches/go-build"), ("go", "go/pkg/mod"), ("pip", "Library/Caches/pip"),
        ("swiftpm", "Library/Caches/org.swift.swiftpm"), ("bun", ".bun/install/cache"),
        ("gradle", ".gradle/caches"), ("gradle", ".gradle/wrapper/dists"), ("cocoapods", "Library/Caches/CocoaPods"), ("npm", ".npm/_cacache")
    ]

    func find(_ ids: [String]) -> [Folder] {
        Self.folders.compactMap { id, relative in
            let path = config.home + "/" + relative
            guard ids.contains(id), (try? StorageTransfer.checkPath(path, below: config.home)) != nil,
                  let node = try? StorageTransfer.info(path), let home = try? StorageTransfer.info(config.home),
                  node.st_dev == home.st_dev else { return nil }
            let bytes = DiskUsage.bytes(path)
            return bytes < 1_000_000 ? nil : Folder(id: id, path: path, bytes: bytes)
        }
    }

    /// Caches that are there and that `find` leaves out, with the reason.
    func kept(_ ids: [String]) -> [String] {
        Self.folders.compactMap { id, relative in
            let path = config.home + "/" + relative
            guard ids.contains(id), let reason = obstacle(path) else { return nil }
            return "Keep the \(id) cache at \(path): \(reason), so it is left as it is"
        }
    }

    func obstacle(_ path: String) -> String? {
        if let link = Components.link(at: path, below: config.home) {
            return FileManager.default.fileExists(atPath: path) ? "\(link.path) is a link to \(link.target)" : nil
        }
        do {
            guard let node = try StorageTransfer.info(path) else { return nil }
            if let home = try StorageTransfer.info(config.home), node.st_dev != home.st_dev { return "it is on another volume" }
            _ = try FileManager.default.contentsOfDirectory(atPath: path)
            return nil
        } catch { return "it cannot be read" }
    }

    /// What to know before the first cache is deleted. `tools import` only fills an empty place.
    func keepAdvice(_ folders: [Folder], canImport: (Folder) -> Bool) -> [String] {
        guard !folders.isEmpty else { return [] }
        let home = PathMatching.same(config.home, NSHomeDirectory()) ? "" : " --home " + config.home.shellQuoted
        let commands = folders.filter(canImport).map { folder -> String in
            // The store of npm is the folder above its cache.
            let source = folder.id == "npm" ? (folder.path as NSString).deletingLastPathComponent : folder.path
            return "  macos-offload tools import \(folder.id) \(source.shellQuoted)" + home
        }
        let lines = ["These files are not copied. After you delete them, the tools download or build them again."]
        guard !commands.isEmpty else { return lines }
        return lines + ["To keep a cache that has a command below, do not delete it yet. After setup and before you use the tool, run the command. "
            + "The place of that cache on the SSD must still be empty."] + commands
    }

    /// Why this folder is not an old cache. Nil when nothing uses it.
    func reasonToKeep(_ folder: Folder) throws -> String? {
        for key in ToolStorage.all.first(where: { $0.id == folder.id })?.settings ?? [] {
            guard let value = environment[key], value.hasPrefix("/") else { continue }
            if PathMatching.same(value, folder.path) || PathMatching.isDescendant(folder.path, of: value)
                || PathMatching.isDescendant(value, of: folder.path) { return "your setting \(key) uses it" }
        }
        if folder.id == "cargo", ToolStorage.cargoSettingsHaveRelativePath(home: config.home) {
            return "~/.cargo has settings with relative paths, so cargo still uses it for projects outside your home"
        }
        if folder.id == "cocoapods", ToolStorage.podSettingsNameCache(home: config.home) {
            return "~/.cocoapods/config.yaml sets the cache folder, so pod can still use it"
        }
        return try EjectPreparation(runner: actions.runner).user(of: folder.path, tools: Self.programs[folder.id] ?? []).map {
            "\($0) uses it. Quit it and run macos-offload tools clean"
        }
    }

    /// Programs that use their cache without naming it in their arguments.
    private static let programs = [
        "homebrew": ["brew", "brew.rb"], "cargo": ["cargo", "rustc"], "uv": ["uv", "uvx"], "go": ["go"], "pip": ["pip", "pip3"],
        "swiftpm": ["swift-build", "swift-package", "swift-run", "swift-test"], "bun": ["bun", "bunx"], "gradle": ["gradle", "gradlew"],
        "cocoapods": ["pod"],
        "npm": ["npm", "npx", "npm-cli.js", "npx-cli.js"]
    ]

    /// Only for tools whose storage on the disk is in use. Without that, deleting saves nothing.
    /// `confirm` sees the list first. Only what it accepted is deleted.
    func clean(dryRun: Bool, confirm: (([String]) -> Bool)? = nil) throws -> [String] {
        var found: [Folder] = []
        func work(_ dryRun: Bool, _ accepted: Set<String>? = nil) throws -> [String] {
            try MountOperation.requireClear(config)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else {
                throw CommandError("no disk is set up. Run macos-offload setup first", exitCode: 78)
            }
            let current = try actions.resolvedConfig(config)
            let ready = ToolStorage.all.filter { tool in
                saved.components?.contains(tool.id) == true && (try? tool.verify(tool.directory(current, saved), current)) != nil
            }
            // The second pass is only about what the user accepted.
            var lines: [String] = accepted == nil ? kept(ready.map(\.id)) : []
            for folder in find(ready.map(\.id)) where accepted?.contains(folder.path) != false {
                let what = folder.name
                if let reason = try reasonToKeep(folder) { lines.append("Keep the \(what): \(reason)"); continue }
                if dryRun { lines.append("Delete the old " + what); found.append(folder); continue }
                do {
                    try StorageTransfer.checkPath(folder.path, below: config.home)
                    try StorageTransfer.removeTree(folder.path)
                    lines.append("Deleted the old " + what)
                } catch { lines.append("Warning: could not delete all of the old \(what): \(actions.describe(error))") }
            }
            if dryRun {
                lines += keepAdvice(found) { actions.canImport($0, current, saved) }
            }
            return lines.isEmpty ? ["No old caches to delete"] : lines
        }
        guard !dryRun, let confirm else {
            return try dryRun ? work(true) : MountLifecycleFiles.withLock(config: config, fileManager: .default) { try work(false) }
        }
        // The user can take a long time to answer, so nothing is locked here.
        let lines = try work(true)
        guard !found.isEmpty else { return lines }
        guard confirm(lines) else { return ["Nothing was deleted"] }
        let accepted = Set(found.map(\.path))
        return try MountLifecycleFiles.withLock(config: config, fileManager: .default) { try work(false, accepted) }
    }
}

extension MountActions {
    public func cleanToolCaches(config: StorageConfig, dryRun: Bool, confirm: (([String]) -> Bool)? = nil) throws -> [String] {
        try OldCaches(config: config, actions: self).clean(dryRun: dryRun, confirm: confirm)
    }
}

/// A marked block in ~/.zshrc that puts the launchers first and covers other programs.
struct ShellSettings {
    let config: StorageConfig
    /// The folder where zsh looks for its settings.
    var folder: String?
    var file: String { (folder ?? config.home) + "/.zshrc" }

    /// `ZDOTDIR`, which is often set in ~/.zshenv. Only zsh itself can tell. Nil for the home.
    static func folder(config: StorageConfig, runner: CommandRunning) -> String? {
        // The setting of this session says nothing about another home.
        let clean = config.home == NSHomeDirectory() ? [] : ["-u", "ZDOTDIR"]
        guard let result = try? runner.run("/usr/bin/env", arguments: clean + ["HOME=" + config.home, "/bin/zsh", "-c", "print -r -- \"${ZDOTDIR-}\""],
                                           environment: [:], timeoutSeconds: 10), result.succeeded,
              let path = result.stdout.split(separator: "\n").last.map(String.init), path.hasPrefix("/"),
              !PathMatching.same(path, config.home) else { return nil }
        return path
    }

    /// Also from ~/.zshrc, because the setting can be newer than the block.
    static func remove(config: StorageConfig, runner: CommandRunning, dryRun: Bool = false) -> [String] {
        let other = folder(config: config, runner: runner).map { ShellSettings(config: config, folder: $0).remove(dryRun: dryRun) } ?? []
        return ShellSettings(config: config).remove(dryRun: dryRun) + other
    }
    private static let start = "# >>> macos-offload >>>"
    private static let end = "# <<< macos-offload <<<"

    /// An open shell follows the disk. The hooks compare names, without a new process, and ask
    /// this tool again only after a disk came or went. The one before a command is for a disk
    /// that went while the shell was waiting.
    static func lines(_ tool: String, root: String = "/Volumes") -> String {
        let extra = root == "/Volumes" || root.hasPrefix("/Volumes/") ? "" : "\n    [[ ! -e \(root.shellQuoted) ]] || disks+=(root)"
        return """
        if [ -x \(tool.shellQuoted) ]; then
          export PATH="$HOME/.local/bin:$PATH"
          _macos_offload_env() {
            emulate -L zsh
            local -a disks=(/Volumes/*(N))\(extra)
            [[ "${(F)disks}" != "$_macos_offload_disks" ]] || return 0
            typeset -g _macos_offload_disks="${(F)disks}"
            local settings="$(\(tool.shellQuoted) tools env 2>/dev/null)"
            [[ "$settings" != unset* ]] || print -u2 "macos-offload: SSD storage unavailable, tools use their normal folders"
            eval "$settings"
          }
          _macos_offload_disks=none
          _macos_offload_env
          autoload -Uz add-zsh-hook
          add-zsh-hook precmd _macos_offload_env
          add-zsh-hook preexec _macos_offload_env
        fi
        """
    }

    private func block(_ tool: String) -> String { "\n\(Self.start)\n\(Self.lines(tool, root: config.root))\n\(Self.end)\n" }

    private func text() throws -> String {
        guard let node = try StorageTransfer.info(file) else { return "" }
        guard node.st_mode & S_IFMT == S_IFREG, node.st_nlink == 1, node.st_uid == getuid(), node.st_mode & S_IWUSR != 0 else {
            throw CommandError("\(file) is a link or not yours to edit", exitCode: 78)
        }
        return try String(contentsOfFile: file, encoding: .utf8)
    }

    /// The range of the block, with the empty line that came with it. Nil without a block.
    private func range(in text: String) throws -> Range<String.Index>? {
        guard let first = text.range(of: Self.start) else { return nil }
        guard let last = text.range(of: Self.end + "\n", range: first.upperBound..<text.endIndex),
              !text[last.upperBound...].contains(Self.start) else {
            throw CommandError("the macos-offload block in \(file) is not complete. Edit it by hand", exitCode: 78)
        }
        let before = text[..<first.lowerBound]
        return (before.hasSuffix("\n") ? text.index(before: first.lowerBound) : first.lowerBound)..<last.upperBound
    }

    private func save(_ text: String) throws {
        let mode = try StorageTransfer.info(file)?.st_mode ?? 0o644
        try Data(text.utf8).write(to: URL(fileURLWithPath: file), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: Int(mode & 0o777)], ofItemAtPath: file)
    }

    func install(_ tool: String) throws {
        var text = try text()
        if let range = try range(in: text) { text.replaceSubrange(range, with: block(tool)) } else {
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            text += block(tool)
        }
        try save(text)
    }

    func remove(dryRun: Bool = false) -> [String] {
        do {
            var text = try text()
            guard let range = try range(in: text) else { return [] }
            text.removeSubrange(range)
            if !dryRun { try save(text) }
            return ["Remove the macos-offload block from \(file)"]
        } catch {
            // Nothing of ours is in a file that cannot be read this way.
            guard (try? String(contentsOfFile: file, encoding: .utf8))?.contains(Self.start) == true else { return [] }
            return ["Warning: remove the macos-offload block from \(file) by hand: \((error as? CommandError)?.message ?? error.localizedDescription)"]
        }
    }
}
