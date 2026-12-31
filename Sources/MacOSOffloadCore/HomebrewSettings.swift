import Darwin
import Foundation

/// `HOMEBREW_CACHE` in the settings file that Homebrew reads however it is started, also with its full
/// path and by other programs. Homebrew has no fallback for a cache on a disk that is away, so the line
/// is only there while the store can be used. Only the agent writes it, because only the agent sees the
/// disk go, and it takes the line away when it stops.
struct HomebrewSettings {
    static let variable = "HOMEBREW_CACHE"
    /// Names the value of our line, so that a line that the user changed is not taken for ours.
    private static let note = "# macos-offload sets this while the SSD is ready: "

    let config: StorageConfig
    /// Homebrew reads these first, so our line would win over a choice in them.
    var shared = ["/etc/homebrew/brew.env", "/opt/homebrew/etc/homebrew/brew.env", "/usr/local/etc/homebrew/brew.env"]

    var file: String { config.home + "/.homebrew/brew.env" }
    /// The file wins over the environment. This remembers that the user has another cache there.
    private var choice: String { config.applicationSupportDirectory + "/homebrew-cache-is-set" }

    /// `store` is nil while Homebrew has to use its normal cache. Leaves a file alone that the user
    /// links to another place, and a cache that the user chose.
    func set(_ store: String?) throws { try locked { try write(store) } }

    /// The caller has the lock: the choice and the file belong together.
    private func write(_ store: String?) throws {
        let old = try text()
        let rest = Self.withoutOurs(old ?? "")
        var new = rest
        if let store, !store.contains(where: \.isNewline), access(choice, F_OK) != 0, !hasChoice(in: rest) {
            new = rest + (rest.isEmpty || rest.hasSuffix("\n") ? "" : "\n") + "\(Self.note)\(store)\n\(Self.variable)=\(store)\n"
        }
        guard new != old ?? "" else { return }
        let folder = (file as NSString).deletingLastPathComponent
        if new.isEmpty {
            guard unlink(file) == 0 || errno == ENOENT else { throw Self.failure(file) }
            // Only goes away when nothing else is in it.
            rmdir(folder)
            return
        }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try new.write(toFile: file, atomically: true, encoding: .utf8)
    }

    /// The agent, a launcher and an install are programs of their own. Nobody holds this for longer than
    /// it takes to write a small file in the home folder.
    private func locked(_ body: () throws -> Void) throws {
        try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
        let folder = open(config.applicationSupportDirectory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw Self.failure(config.applicationSupportDirectory) }
        // A child that another thread starts has a copy until its exec, so a close alone is not enough.
        defer {
            flock(folder, LOCK_UN)
            close(folder)
        }
        let end = ContinuousClock.now + .seconds(2)
        while flock(folder, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, .now < end else { throw Self.failure(file) }
            usleep(10_000)
        }
        try body()
    }

    /// True when there was a line of ours.
    func remove(dryRun: Bool) throws -> Bool {
        let hasLine = try text().map { Self.withoutOurs($0) != $0 } == true
        if !dryRun, hasLine || access(choice, F_OK) == 0 {
            try locked {
                try write(nil)
                forgetChoice()
            }
        }
        return hasLine
    }

    /// Whether these settings of a shell name a cache of the user. Homebrew passes its cache on to the
    /// programs that it starts, and that is no choice.
    func isChosen(_ environment: [String: String], made: Bool) -> Bool {
        guard let value = environment[Self.variable], !value.isEmpty, !made else { return false }
        return environment["HOMEBREW_BREW_FILE"] == nil && !PathMatching.same(value, config.home + "/Library/Caches/Homebrew")
    }

    func keepChoice() throws {
        try locked {
            try Data().write(to: URL(fileURLWithPath: choice))
            try write(nil)
        }
    }

    func forgetChoice() { unlink(choice) }

    private func hasChoice(in own: String) -> Bool {
        ([own] + shared.compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }).contains { text in
            text.split(whereSeparator: \.isNewline).contains { $0.drop(while: \.isWhitespace).hasPrefix(Self.variable + "=") }
        }
    }

    private func text() throws -> String? {
        try StorageTransfer.checkPath((file as NSString).deletingLastPathComponent, below: config.home)
        guard let node = try StorageTransfer.info(file) else { return nil }
        guard node.st_mode & S_IFMT == S_IFREG, node.st_nlink == 1, node.st_uid == getuid() else {
            throw CommandError("refusing to edit a linked or unowned file: \(file)", exitCode: 78)
        }
        return try String(contentsOfFile: file, encoding: .utf8)
    }

    /// Takes away the note and the line that it names, and nothing else. A line with another value is
    /// from the user. Split by scalars, because Swift takes \r\n for one character.
    private static func withoutOurs(_ text: String) -> String {
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func plain(_ line: String) -> String { line.hasSuffix("\r") ? String(line.dropLast()) : line }
        let ours = Set(lines.filter { $0.hasPrefix(note) }.map { variable + "=" + plain($0).dropFirst(note.count) })
        guard !ours.isEmpty else { return text }
        return lines.filter { !$0.hasPrefix(note) && !ours.contains(plain($0)) }.joined(separator: "\n")
    }

    private static func failure(_ path: String) -> CommandError {
        CommandError("cannot change \(path): \(String(cString: strerror(errno)))", exitCode: 74)
    }
}

extension MountActions {
    /// Nil while Homebrew has to use its normal cache. Any problem with the disk or the store means that.
    func homebrewStore(_ given: StorageConfig) -> String? {
        func store() throws -> String? {
            guard let tool = ToolStorage.all.first(where: { $0.id == "homebrew" }),
                  let saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager),
                  saved.components?.contains(tool.id) == true else { return nil }
            try MountOperation.requireClear(given)
            let config = try quickConfig(given)
            let path = try tool.directory(config, saved)
            try tool.verify(path, config)
            return path
        }
        return (try? store()) ?? nil
    }

    /// Before the agent starts, because the user can have set another cache in this shell.
    func planHomebrewSettings(_ ids: [String], config: StorageConfig, dryRun: Bool) throws -> [String] {
        guard ids.contains("homebrew"), let tool = ToolStorage.all.first(where: { $0.id == "homebrew" }) else { return [] }
        let settings = HomebrewSettings(config: config)
        if settings.isChosen(environment, made: !tool.madeSettings(environment, config).isEmpty) {
            if !dryRun { try settings.keepChoice() }
            return ["Keep the Homebrew cache that you set with HOMEBREW_CACHE"]
        }
        if !dryRun { settings.forgetChoice() }
        return ["While the SSD is ready, the agent sets HOMEBREW_CACHE in \(settings.file)"]
    }
}

/// The line of a running agent. Its end can come while a round is still looking at the disk.
final class HomebrewLine: @unchecked Sendable {
    private let settings: HomebrewSettings
    private let rounds = NSLock()
    private let lock = NSLock()
    private var hasEnded = false

    init(_ config: StorageConfig) { settings = HomebrewSettings(config: config) }

    func set(_ store: String?) throws { try lock.withLock { if !hasEnded { try settings.set(store) } } }

    /// One look at a time, so that an old answer about the disk is never written after a newer one. The
    /// end does not wait for a look, because a disk that is going away can hold that up.
    func refresh(_ store: () -> String?) throws { try rounds.withLock { try set(store()) } }

    func end() throws {
        try lock.withLock {
            hasEnded = true
            try settings.set(nil)
        }
    }
}
