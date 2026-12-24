import Darwin
import Foundation

/// Resolve the next executable on every call so PATH-based version managers still work.
/// A missing offload binary must not strand the package manager needed to reinstall it.
struct ToolLaunchers {
    let config: StorageConfig
    let ids: [String]
    private var directory: String { config.home + "/.local/bin" }
    private var commands: [(String,String)] {
        [("homebrew","brew"),("npm","npm"),("npm","npx")].filter { ids.contains($0.0) }
    }

    private func body(_ id: String, _ name: String, _ binary: String, root: String) -> String {
        """
        #!/bin/zsh -f
        \(ShimTemplates.toolMarker)\(binary)
        for dir in "$path[@]"; do
          candidate="$dir/\(name)"
          [[ "$dir" == /* && -x "$candidate" && -f "$candidate" && ! "$candidate" -ef "$0" ]] || continue
          if [[ -x \(binary.shellQuoted) && -f \(config.mountConfigurationPath.shellQuoted) && "${MACOS_OFFLOAD_SHIM_BYPASS:-}" != 1 ]]; then
            exec \(binary.shellQuoted) tools shim \(id) --home \(config.home.shellQuoted) --root \(root.shellQuoted) -- "$candidate" "$@"
          fi
          exec "$candidate" "$@"
        done
        print -u2 'macos-offload: \(name) not found after the launcher on PATH'
        exit 127
        """
    }

    private func existing(_ id: String, _ name: String) throws -> String? {
        let path = directory + "/" + name
        try StorageTransfer.checkPath(directory, below: config.home)
        guard let node = try StorageTransfer.info(path) else { return nil }
        guard node.st_mode & S_IFMT == S_IFREG, node.st_uid == getuid(), node.st_nlink == 1,
              node.st_size < 65536, let text = try? String(contentsOfFile: path, encoding: .utf8),
              let binary = ShimTemplates.toolPath(inShim: text),
              // A launcher for another storage root is still ours.
              let root = ShimTemplates.root(in: text, after: " --home \(config.home.shellQuoted) --root ", before: " -- \"$candidate\""),
              text == body(id, name, binary, root: root) else {
            throw CommandError("preserving unrelated or edited launcher at \(path)", exitCode: 78)
        }
        return text
    }

    func install(_ binary: String, dryRun: Bool, undo: inout [() throws -> Void]) throws -> [String] {
        guard !commands.isEmpty else { return [] }
        guard !binary.contains("\n"), !config.home.contains("\n"), !config.root.contains("\n") else {
            throw CommandError("invalid newline in launcher path", exitCode: 78)
        }
        var plan: [String] = []
        let pending = try commands.map { ($0, $1, try existing($0, $1)) }
        for (id, name, old) in pending {
            let path = directory + "/" + name
            let text = body(id, name, binary, root: config.root)
            plan.append("Use \(path) for \(id) storage")
            if dryRun || old == text { continue }
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let stage = directory + "/.offload-" + UUID().uuidString
            try Data(text.utf8).write(to: URL(fileURLWithPath: stage), options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: stage)
            if let old {
                guard try existing(id,name) == old, rename(stage,path) == 0 else {
                    throw CommandError("cannot update launcher \(path)")
                }
            } else {
                try StorageTransfer.renameExclusive(stage, path)
            }
            undo.append {
                guard try existing(id,name) == text else { return }
                if let old {
                    try old.write(toFile: path, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: path)
                } else { try FileManager.default.removeItem(atPath: path) }
            }
        }
        let search = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        for (_, name) in commands where !dryRun {
            let first = search.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
            if first != directory + "/" + name {
                plan.append("Warning: put \(directory) first on PATH to activate the \(name) launcher")
            }
        }
        return plan
    }

    func remove() -> [String] {
        var warnings: [String] = []
        for (id,name) in commands {
            do {
                guard try existing(id,name) != nil else { continue }
                try FileManager.default.removeItem(atPath: directory + "/" + name)
            } catch { warnings.append("Kept \(directory)/\(name): \(error)") }
        }
        return warnings
    }
}
