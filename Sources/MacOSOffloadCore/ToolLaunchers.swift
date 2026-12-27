import Darwin
import Foundation

/// Resolve the next executable on every call so PATH-based version managers still work.
/// A missing offload binary must not strand the package manager needed to reinstall it.
struct ToolLaunchers {
    let config: StorageConfig
    let ids: [String]
    /// Components that came with the default profile and were not named. A launcher that cannot
    /// be written is no reason to refuse everything else.
    var optional: Set<String> = []
    private var directory: String { config.home + "/.local/bin" }
    private var commands: [(String,String)] {
        Self.commands.filter { ids.contains($0.0) }
    }
    static let commands = [("homebrew","brew"),("cargo","cargo"),("uv","uv"),("uv","uvx"),("go","go"),("pip","pip"),("pip","pip3"),
                           ("swiftpm","swift"),("bun","bun"),("bun","bunx"),("gradle","gradle"),("npm","npm"),("npm","npx")]
    /// Only made for a program that exists, because scripts look for these names to learn
    /// whether it does. `tools run` and `tools env` work without them, so none is essential.
    private static func isExtra(_ id: String) -> Bool { !["homebrew", "npm"].contains(id) }
    var search = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")

    private func found(_ name: String) -> String? {
        search.map { $0 + "/" + name }.first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func hasProgram(_ name: String) -> Bool {
        search.contains { folder in
            folder.hasPrefix("/") && !PathMatching.same(folder, directory) && FileManager.default.isExecutableFile(atPath: folder + "/" + name)
        }
    }

    private func body(_ id: String, _ name: String, _ binary: String, root: String) -> String {
        """
        #!/bin/bash -p
        \(ShimTemplates.toolMarker)\(binary)
        # Plain names would replace exported variables. bash -p keeps all others, zsh does not.
        # A version manager can start this launcher again in the same process, and so can a
        # program such as cargo-lint. Only after five starts of one program within ten seconds
        # is it a loop. Then go on to the next program on PATH and count again.
        _offload_count=0 _offload_since= _offload_tried=
        if [[ "${MACOS_OFFLOAD_LAUNCHED:-}" == "$$:\(name):"* ]]; then
          _offload_tried="${MACOS_OFFLOAD_LAUNCHED#"$$:\(name):"}"
          _offload_count="${_offload_tried%%:*}" _offload_tried="${_offload_tried#*:}"
          _offload_since="${_offload_tried%%:*}" _offload_tried="${_offload_tried#*:}"
          _offload_now="$(/bin/date +%s)"
          if [[ "$_offload_count" != [1-5] || "$_offload_since" == *[!0-9]* ]] || (( _offload_now - ${_offload_since:-$_offload_now} > 10 )); then
            _offload_count=0 _offload_since= _offload_tried=
          fi
          _offload_since="${_offload_since:-$_offload_now}"
        fi
        _offload_rest="$PATH:"
        while [[ -n "$_offload_rest" ]]; do
          _offload_program="${_offload_rest%%:*}/\(name)"
          _offload_rest="${_offload_rest#*:}"
          [[ "$_offload_program" == /* && -x "$_offload_program" && -f "$_offload_program" && ! "$_offload_program" -ef "$0" ]] || continue
          if [[ ":$_offload_tried:" == *":$_offload_program:"* ]]; then
            [[ "$_offload_tried" == *":$_offload_program" ]] && (( _offload_count < 5 )) || continue
          else
            _offload_count=0 _offload_since= _offload_tried="$_offload_tried:$_offload_program"
          fi
          export MACOS_OFFLOAD_LAUNCHED="$$:\(name):$(( _offload_count + 1 )):$_offload_since:$_offload_tried"
          if [[ -x \(binary.shellQuoted) && -f \(config.mountConfigurationPath.shellQuoted) && "${MACOS_OFFLOAD_SHIM_BYPASS:-}" != 1 ]]; then
            exec \(binary.shellQuoted) tools shim \(id) --home \(config.home.shellQuoted) --root \(root.shellQuoted) -- "$_offload_program" "$@"
          fi
          exec "$_offload_program" "$@"
        done
        echo 'macos-offload: \(name) not found after the launcher on PATH' >&2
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
              let root = ShimTemplates.argument(in: text, after: " --home \(config.home.shellQuoted) --root ", before: " -- \"$_offload_program\""),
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
        var skipped: Set<String> = []
        func skip(_ id: String, _ name: String, _ error: Error) throws {
            guard optional.contains(id) || Self.isExtra(id) else { throw error }
            skipped.insert(name)
            let reason = (error as? CommandError)?.message ?? error.localizedDescription
            plan.append("Warning: could not set up the \(name) launcher, so \(name) may use its normal cache on this Mac. \(reason). Resolve this and run mounts repair to use the SSD\(ToolStorage.shellIDs.contains(id) ? ", or use tools env in your shell" : "").")
        }
        var pending: [(String, String, String?)] = []
        var absent: [String] = []
        for (id, name) in commands {
            if Self.isExtra(id), !hasProgram(name), access(directory + "/" + name, F_OK) != 0 {
                absent.append(name)
                skipped.insert(name)
                continue
            }
            do { pending.append((id, name, try existing(id, name))) } catch { try skip(id, name, error) }
        }
        for (id, name, old) in pending {
            do { try write(id, name, old) } catch { try skip(id, name, error) }
        }
        func write(_ id: String, _ name: String, _ old: String?) throws {
            let path = directory + "/" + name
            let text = body(id, name, binary, root: config.root)
            let use = "Use \(path) for \(id) storage"
            if dryRun || old == text { plan.append(use); return }
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let stage = directory + "/.offload-" + UUID().uuidString
            defer { unlink(stage) }
            try Data(text.utf8).write(to: URL(fileURLWithPath: stage), options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: stage)
            if let old {
                guard try existing(id,name) == old, rename(stage,path) == 0 else {
                    throw CommandError("cannot update launcher \(path)")
                }
            } else {
                try StorageTransfer.renameExclusive(stage, path)
            }
            plan.append(use)
            undo.append {
                guard try existing(id,name) == text else { return }
                if let old {
                    try old.write(toFile: path, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: path)
                } else { try FileManager.default.removeItem(atPath: path) }
            }
        }
        if !absent.isEmpty {
            plan.append("No launcher for \(absent.joined(separator: ", ")), not found on PATH. Run mounts repair after you install one.")
        }
        let hidden = dryRun ? [] : commands.map(\.1).filter { name in
            !skipped.contains(name) && found(name).map { PathMatching.same($0, directory + "/" + name) } != true
        }
        if !hidden.isEmpty {
            plan.append("Warning: put \(directory) first on PATH to activate the launchers for \(hidden.joined(separator: ", "))")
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
