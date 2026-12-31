import Darwin
import Foundation

/// Tools that keep several caches in one store. `tools import` puts each one where the settings of
/// `ToolStorage.apply` make the tool look, and copies nothing else. The folders are from the
/// Cargo Book (Cargo Home), the Go Modules Reference (module cache), the source of the Go build
/// cache and the Gradle manual (Gradle User Home).
struct CacheLayout: Sendable {
    /// Below the whole folder of the tool.
    let inner: String
    /// Below the store.
    let place: String
    /// Below the home, without any setting.
    let usual: String
    /// Whether a folder in another place is this cache, by what is in it.
    let isCache: @Sendable (String) -> Bool

    static let all: [String: [CacheLayout]] = [
        "cargo": [
            .init(inner: "registry", place: "registry", usual: ".cargo/registry") { has("index", in: $0) && has("cache", in: $0) },
            .init(inner: "git", place: "git", usual: ".cargo/git") { has("db", in: $0) && has("checkouts", in: $0) }
        ],
        "go": [
            .init(inner: "pkg/mod", place: "modules", usual: "go/pkg/mod", isCache: isModuleCache),
            .init(inner: "modules", place: "modules", usual: "go/pkg/mod", isCache: isModuleCache),
            // Go makes all folders from 00 to ff at once.
            .init(inner: "build", place: "build", usual: "Library/Caches/go-build") { has("00", in: $0) && has("ff", in: $0) }
        ],
        "gradle": [
            .init(inner: "caches", place: "caches", usual: ".gradle/caches") { path in
                names(path).contains { $0.wholeMatch(of: #/(modules|jars|journal|transforms|build-cache)-\d+/#) != nil }
            },
            .init(inner: "wrapper/dists", place: "wrapper/dists", usual: ".gradle/wrapper/dists") { path in
                names(path).contains { $0.wholeMatch(of: #/gradle-.+-(bin|all)/#) != nil }
            },
            .init(inner: "jdks", place: "jdks", usual: ".gradle/jdks") { path in
                // The names in it are free, so only its place tells.
                let folder = path as NSString
                return folder.lastPathComponent == "jdks" && has("caches", in: folder.deletingLastPathComponent)
            }
        ]
    ]

    private static let isModuleCache: @Sendable (String) -> Bool = { has("cache/download", in: $0) }

    private static func names(_ path: String) -> Set<String> { (try? StorageTransfer.entries(path)) ?? [] }

    private static func has(_ name: String, in path: String) -> Bool { isFolder(path + "/" + name) }

    private static func isFolder(_ path: String) -> Bool {
        (try? StorageTransfer.info(path)).flatMap { $0 }.map { $0.st_mode & S_IFMT == S_IFDIR } == true
    }

    /// The caches in `path`, which is one of them or the whole folder of the tool.
    static func parts(_ layout: [CacheLayout], in path: String, tool: String, home: String) throws -> [(source: String, place: String)] {
        func isKnown(_ part: CacheLayout, _ folder: String) -> Bool {
            PathMatching.same(folder, home + "/" + part.usual) || part.isCache(folder)
        }
        if let part = layout.first(where: { isKnown($0, path) }) { return [(path, part.place)] }
        var found: [(source: String, place: String)] = []
        for part in layout where !found.contains(where: { $0.place == part.place }) {
            let folder = path + "/" + part.inner
            if let node = try StorageTransfer.info(folder), node.st_mode & S_IFMT == S_IFLNK {
                throw CommandError("\(folder) is a link. Import the folder that it leads to. Nothing was copied", exitCode: 78)
            }
            if isFolder(folder), isKnown(part, folder) { found.append((folder, part.place)) }
        }
        guard found.isEmpty else { return found }
        let usual = layout.map { "~/" + $0.usual }
        let places = usual.enumerated().filter { usual.firstIndex(of: $1) == $0 }.map(\.element)
        throw CommandError("cannot tell which \(tool) cache is in \(path). Name one of these folders or a copy of it: "
            + places.joined(separator: ", ") + ". Nothing was copied", exitCode: 78)
    }
}

extension MountActions {
    /// Into the store that is in use, so that a second cache of the same tool has a place too.
    func importCaches(_ parts: [(source: String, place: String)], from source: String, of tool: ToolStorage, to store: String,
                      config: StorageConfig, dryRun: Bool) throws -> String {
        let parent = (store as NSString).deletingLastPathComponent
        guard !PathMatching.isDescendant(store, of: source), !PathMatching.isDescendant(source, of: store) else {
            throw CommandError("expected a folder outside \(store)", exitCode: 78)
        }
        var lines: [String] = []
        var bytes: Int64 = 0
        for part in parts {
            let target = store + "/" + part.place
            try StorageTransfer.checkPath(target, below: config.root)
            if try StorageTransfer.info(target) != nil, try !StorageTransfer.entries(target).isEmpty {
                throw CommandError("refusing to replace occupied \(tool.id) storage at \(target)", exitCode: 78)
            }
            let size = try StorageTransfer.measure(part.source)
            bytes += size.bytes
            lines.append("Copy and verify \(part.source) at \(target), keeping the source")
            lines += StorageTransfer.skipNote(size.skipped, in: tool.id)
        }
        if parts.contains(where: { $0.source != source }) {
            lines.append("Everything else in \(source) stays there and is not copied, such as sign-ins, settings and programs")
        }
        try StorageTransfer.checkSpace(needed: bytes, available: SpaceReserve.volumeFreeBytes(at: parent), path: parent)
        guard !dryRun else { return lines.joined(separator: "\n") }

        let stage = parent + "/.offload-" + UUID().uuidString
        let private700: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fileManager.createDirectory(atPath: stage, withIntermediateDirectories: false, attributes: private700)
        func copy(_ index: Int) -> String { stage + "/\(index)" }
        do {
            for (index, part) in parts.enumerated() {
                try fileManager.createDirectory(atPath: copy(index), withIntermediateDirectories: false, attributes: private700)
                try StorageTransfer.copy(part.source, to: copy(index))
            }
            guard try resolvedConfig(config) == config else { throw CommandError("volume changed") }
            if try StorageTransfer.info(store) == nil {
                try fileManager.createDirectory(atPath: store, withIntermediateDirectories: false, attributes: private700)
            }
            try tool.verify(store, config)
            for (index, part) in parts.enumerated() {
                let target = store + "/" + part.place
                try fileManager.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try StorageTransfer.publish(copy(index), at: target)
            }
        } catch { throw CommandError("\(describe(error)). Check retained staging directory \(stage)") }
        rmdir(stage)
        return lines.joined(separator: "\n")
    }
}
