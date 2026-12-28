import Darwin
import Foundation

/// Two lines in ~/Library/Logs for each command that changed something, or tried to: one before the
/// first change and one at the end, with the same id. Without the second one the command was
/// stopped. A log that cannot be written never stops a command.
public final class OperationLog {
    /// After this many bytes the file gets the suffix .1 and replaces the previous one.
    static let limit = 1_000_000

    private struct Entry: Encodable {
        let id: String
        let event: String
        let time: String
        let version: String
        let command: String
        let components: [String]
        var result: String?
        var exitCode: Int32?
        var error: String?
        var backups: [String]?
        var actions: [String]?
    }

    private let id = UUID().uuidString
    private var isStarted = false

    private let home: String
    private let command: String
    private let named: [String]
    private let before: [String]
    /// Their list says nothing about a command that works on an Xcode or a simulator.
    private let usesComponents: Bool
    private let keepsError: Bool
    private var actions: [String] = []
    private var isCancelled = false

    /// Nil for a command that only reads, and for a dry run.
    public init?(arguments: [String], defaultHome: String = NSHomeDirectory()) {
        guard let count = Self.words(arguments) else { return nil }
        let given = Self.options(Array(arguments.dropFirst(count)))
        home = given.last { $0.name == "--home" }?.value ?? defaultHome
        let words = Array(arguments.prefix(count))
        // The log is in that home, so it does not repeat it.
        let options = given.filter { $0.name != "--home" }.flatMap { [$0.name] + [$0.value].compactMap { $0 } }
        command = (words + options).map(\.shellQuoted).joined(separator: " ")
        let lists = given.filter { ["--only", "--add"].contains($0.name) }.compactMap(\.value)
        let ids = lists.flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        named = ids + (words[0] == "tools" ? Array(words.dropFirst(2).prefix(1)) : [])
        usesComponents = !["xcodes", "sim"].contains(words[0]) || words.contains("install-profile")
        // These pass on what other programs print.
        keepsError = !(words[0] == "xcodes" && ["install", "runtime-download"].contains(words[1]))
        before = Self.installed(home)
    }

    public func record(_ lines: [String]) { actions += lines }

    /// For a question that the user answered with no.
    public func cancel() { isCancelled = true }

    /// Before the first change. A command that is refused earlier leaves nothing in the log.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        write(entry("start", installed: before))
    }

    public func finish(exitCode: Int32, error: String? = nil) {
        // 64 is a wrong command line, which starts nothing.
        guard isStarted || !isCancelled && exitCode != 64 && error?.contains("Nothing was changed") != true else { return }
        let after = Self.installed(home)
        var entry = entry("end", installed: after.isEmpty ? before : after, changed: Set(before).symmetricDifference(after))
        entry.result = exitCode == 0 ? "ok" : "failed"
        entry.exitCode = exitCode
        entry.error = keepsError ? error.map { Self.short($0) } : nil
        entry.backups = Self.backups(in: actions + (error?.components(separatedBy: "\n") ?? []))
        entry.actions = actions.prefix(100).map { Self.short($0) }
        write(entry)
    }

    private func entry(_ event: String, installed: [String], changed: Set<String> = []) -> Entry {
        var ids = Set(named).union(changed)
        if ids.isEmpty, usesComponents { ids = Set(installed) }
        let known = Components.all.map(\.id).filter(ids.contains)
        return Entry(id: id, event: event, time: Date().formatted(.iso8601), version: Version.current.version, command: command, components: known)
    }

    private func write(_ entry: Entry) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let line = try? encoder.encode(entry) else { return }
        write(line + Data("\n".utf8))
    }

    private func write(_ line: Data) {
        let folder = home + "/Library/Logs"
        let path = folder + "/macos-offload.log"
        guard let owner = try? StorageTransfer.info(home), (try? StorageTransfer.checkPath(folder, below: home)) != nil,
              (try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)) != nil else { return }
        if let node = try? StorageTransfer.info(path), node.st_mode & S_IFMT == S_IFREG, node.st_size + Int64(line.count) > Self.limit {
            rename(path, path + ".1")
        }
        let file = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard file >= 0 else { return }
        defer { close(file) }
        // With sudo, the file still belongs to the user.
        if geteuid() == 0 { _ = fchown(file, owner.st_uid, owner.st_gid) }
        _ = line.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
    }

    private static func installed(_ home: String) -> [String] {
        let config = StorageConfig(root: "/", home: home)
        guard let saved = (try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default)).flatMap({ $0 }) else { return [] }
        return (try? Components.installedIDs(saved: saved)) ?? []
    }

    private static func short(_ text: String) -> String { text.count > 500 ? String(text.prefix(500)) + "..." : text }

    private static func backups(in lines: [String]) -> [String] {
        var paths: [String] = []
        for line in lines {
            if line.hasPrefix("Verify backup of "), let range = line.range(of: " at /") {
                paths.append("/" + line[range.upperBound...])
            }
            let failed = "The backup of this attempt stays on the SSD: "
            if line.hasPrefix(failed) {
                let rest = String(line.dropFirst(failed.count))
                let list = rest.range(of: ". Delete it yourself").map { String(rest[..<$0.lowerBound]) } ?? rest
                paths += list.components(separatedBy: ", /").enumerated().map { $0.offset == 0 ? $0.element : "/" + $0.element }
            }
        }
        return paths
    }

    // MARK: - the command line

    /// The number of words before the options, for a command that changes something.
    private static func words(_ arguments: [String]) -> Int? {
        guard let first = arguments.first, !arguments.contains(where: { ["--dry-run", "--help", "-h"].contains($0) }) else { return nil }
        let second = arguments.dropFirst().first ?? ""
        let count: Int
        switch first {
        case "setup", "repair", "init", "eject", "install-shims", "install-launchd", "uninstall-launchd": count = 1
        case "mount", "unmount": count = 2
        case "daemon", "launchd": count = second == "install" ? 2 : 0
        case "mounts":
            let always = ["install", "repair", "uninstall", "restore", "recover", "eject", "compact"].contains(second)
            let reserve = second == "reserve" && (arguments.contains("--release") || arguments.contains("--restore"))
            let real = second == "verify" && options(Array(arguments.dropFirst(2))).contains { $0.name == "--mode" && $0.value == "e2e" }
            count = always || reserve || real ? 2 : 0
        case "tools": count = second == "clean" ? 2 : ["adopt", "import", "export"].contains(second) ? 4 : 0
        case "xcodes":
            if ["install", "adopt", "runtime-download", "runtime-import"].contains(second) { count = 3 }
            else if ["install-profile", "uninstall-profile"].contains(second) { count = 2 }
            else { count = second == "env" && arguments.dropFirst(2).first == "install" ? 3 : 0 }
        case "sim": count = ["recreate", "reset"].contains(second) ? 2 : 0
        default: count = 0
        }
        return count > 0 && arguments.count >= count ? count : nil
    }

    private static let flags: Set<String> = [
        "--yes", "--no-load", "--load", "--unload", "--clean-caches", "--keep-caches", "--shell", "--no-shell", "--app", "--migrate", "--backup-only",
        "--install-shims", "--verbose", "--no-create-images", "--on-reboot", "--sleep", "--leave-on-ssd", "--detach", "--release", "--restore",
        "--keep-artifacts", "--allow-system", "--allow-sim-delete", "--boot", "--verify"
    ]
    private static let valued: Set<String> = [
        "--root", "--home", "--only", "--except", "--add", "--profile", "--scope", "--shim-dir", "--tool-path", "--size-mb", "--directory",
        "--name", "--device-type", "--runtime", "--boot-timeout", "--screenshot", "--mode", "--scratch-root"
    ]

    /// Anything else can be a mistake with a secret in it, so it is left out.
    private static func options(_ arguments: [String]) -> [(name: String, value: String?)] {
        var found: [(name: String, value: String?)] = []
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            index += 1
            if flags.contains(word) { found.append((name: word, value: nil)); continue }
            let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard valued.contains(parts[0]) else { continue }
            if parts.count == 2 { found.append((name: parts[0], value: parts[1])); continue }
            guard index < arguments.count, !arguments[index].hasPrefix("--") else { continue }
            found.append((name: word, value: arguments[index]))
            index += 1
        }
        return found
    }
}
