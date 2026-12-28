import Darwin
import Foundation

/// Space in use on this Mac, not the length of the files. A virtual disk can be far longer.
enum DiskUsage {
    static func bytes(_ path: String) -> Int64 {
        guard let root = strdup(path) else { return 0 }
        defer { free(root) }
        var paths: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let walk = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return 0 }
        defer { fts_close(walk) }
        var total: Int64 = 0
        while let entry = fts_read(walk) {
            let kind = Int32(entry.pointee.fts_info)
            if [FTS_F, FTS_D, FTS_SL, FTS_DEFAULT].contains(kind), let node = entry.pointee.fts_statp { total += Int64(node.pointee.st_blocks) * 512 }
        }
        return total
    }

    static func text(_ bytes: Int64) -> String {
        bytes < 1_000_000 ? "0 MB" : bytes < 1_000_000_000 ? "\(bytes / 1_000_000) MB" : String(format: "%.1f GB", Double(bytes) / 1e9)
    }
}

/// What tools left in their usual folders before their storage moved. Every tool downloads or
/// builds it again.
struct OldCaches {
    struct Folder: Equatable { let id: String; let path: String; let bytes: Int64 }

    let config: StorageConfig
    var actions = MountActions()

    /// Fixed places below the home. A folder that the user chose elsewhere is never looked at.
    static let folders = [
        ("homebrew", "Library/Caches/Homebrew"), ("cargo", ".cargo/registry"), ("cargo", ".cargo/git"), ("uv", ".cache/uv"),
        ("go", "Library/Caches/go-build"), ("go", "go/pkg/mod"), ("pip", "Library/Caches/pip"),
        ("swiftpm", "Library/Caches/org.swift.swiftpm"), ("bun", ".bun/install/cache"),
        ("gradle", ".gradle/caches"), ("gradle", ".gradle/wrapper/dists"), ("npm", ".npm/_cacache")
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

    /// Only for tools whose storage on the disk is in use. Without that, deleting saves nothing.
    func clean(dryRun: Bool) throws -> [String] {
        func work() throws -> [String] {
            try MountOperation.requireClear(config)
            guard let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default) else {
                throw CommandError("no disk is set up. Run macos-offload setup first", exitCode: 78)
            }
            let current = try actions.resolvedConfig(config)
            let ready = ToolStorage.all.filter { tool in
                saved.components?.contains(tool.id) == true && (try? tool.verify(tool.directory(current, saved), current)) != nil
            }
            var lines: [String] = []
            for folder in find(ready.map(\.id)) {
                let what = "\(folder.id) cache at \(folder.path) (\(DiskUsage.text(folder.bytes)))"
                if dryRun { lines.append("Delete the old " + what); continue }
                do {
                    try StorageTransfer.checkPath(folder.path, below: config.home)
                    try StorageTransfer.removeTree(folder.path)
                    lines.append("Deleted the old " + what)
                } catch { lines.append("Warning: could not delete all of the old \(what): \(actions.describe(error))") }
            }
            return lines.isEmpty ? ["No old caches to delete"] : lines
        }
        return try dryRun ? work() : MountLifecycleFiles.withLock(config: config, fileManager: .default, operation: work)
    }
}

extension MountActions {
    public func cleanToolCaches(config: StorageConfig, dryRun: Bool) throws -> [String] {
        try OldCaches(config: config, actions: self).clean(dryRun: dryRun)
    }
}

/// A marked block in ~/.zshrc that puts the launchers first and covers other programs.
struct ShellSettings {
    let config: StorageConfig
    private var file: String { config.home + "/.zshrc" }
    private static let start = "# >>> macos-offload >>>"
    private static let end = "# <<< macos-offload <<<"

    static func lines(_ tool: String) -> String {
        """
        export PATH="$HOME/.local/bin:$PATH"
        [ ! -x \(tool.shellQuoted) ] || eval "$(\(tool.shellQuoted) tools env)"
        """
    }

    private func block(_ tool: String) -> String { "\n\(Self.start)\n\(Self.lines(tool))\n\(Self.end)\n" }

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

    func remove() -> [String] {
        do {
            var text = try text()
            guard let range = try range(in: text) else { return [] }
            text.removeSubrange(range)
            try save(text)
            return ["Remove the macos-offload block from \(file)"]
        } catch {
            // Nothing of ours is in a file that cannot be read this way.
            guard (try? String(contentsOfFile: file, encoding: .utf8))?.contains(Self.start) == true else { return [] }
            return ["Warning: remove the macos-offload block from \(file) by hand: \((error as? CommandError)?.message ?? error.localizedDescription)"]
        }
    }
}
