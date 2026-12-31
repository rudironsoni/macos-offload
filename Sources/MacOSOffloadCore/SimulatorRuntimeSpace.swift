import Foundation

/// What the simulator runtimes of macOS use. They stay on the internal disk, with or without this tool.
public struct SimulatorRuntimeSpace: Codable, Equatable, Sendable {
    public struct Runtime: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let bytes: Int64
    }

    /// Empty when no Xcode can list them.
    public let runtimes: [Runtime]
    /// With the caches that macOS builds for them.
    public let totalBytes: Int64

    public var lines: [String] {
        ["Simulator runtimes use \(DiskUsage.text(totalBytes)) on this Mac. macOS keeps them on the internal disk, so this tool does not move them:"]
            + runtimes.map { Setup.row("\($0.name) (\($0.id))", $0.bytes) }
            + ["  To list them: xcrun simctl runtime list. To delete one that you do not need: xcrun simctl runtime delete ID"]
    }

    /// Where macOS keeps the downloads, the installed images and their caches.
    static var systemFolders: [String] {
        let assets = "/System/Library/AssetsV2"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: assets)) ?? []
        return names.filter { $0.hasSuffix("SimulatorRuntime") }.sorted().map { assets + "/" + $0 }
            + ["Images", "Caches", "Cryptex"].map { "/Library/Developer/CoreSimulator/" + $0 }
    }

    private static let platforms = ["iphonesimulator": "iOS", "watchsimulator": "watchOS", "appletvsimulator": "tvOS", "xrsimulator": "visionOS"]

    /// Reads only. Nil without anything worth a line, and whenever Apple's tools do not answer.
    static func read(_ runner: CommandRunning, folders: [String] = systemFolders) -> SimulatorRuntimeSpace? {
        var runtimes: [Runtime] = []
        var inside: Int64 = 0
        var outside: Int64 = 0
        for item in list(runner) {
            guard let bytes = (item["sizeBytes"] as? NSNumber)?.int64Value, bytes > 0 else { continue }
            let platform = (item["platformIdentifier"] as? String)?.split(separator: ".").last.map(String.init) ?? ""
            let version = item["version"] as? String ?? ""
            let name = (platforms[platform] ?? platform) + " " + version
            runtimes.append(Runtime(id: item["identifier"] as? String ?? "", name: name, bytes: bytes))
            let path = item["path"] as? String ?? ""
            if folders.contains(where: { PathMatching.isDescendant(path, of: $0) }) { inside += bytes } else { outside += bytes }
        }
        let measured = folders.reduce(Int64(0)) { $0 + DiskUsage.bytes($1) }
        let total = max(measured, inside) + outside
        guard total >= 50_000_000 else { return nil }
        return SimulatorRuntimeSpace(runtimes: runtimes.sorted { ($0.name, $0.id) < ($1.name, $1.id) }, totalBytes: total)
    }

    private static func list(_ runner: CommandRunning) -> [[String: Any]] {
        // Without developer tools, xcrun opens a window that offers to install them.
        guard (try? runner.run("/usr/bin/xcode-select", arguments: ["-p"], environment: [:], timeoutSeconds: 10))?.succeeded == true,
              let result = try? runner.run("/usr/bin/xcrun", arguments: ["simctl", "runtime", "list", "-j"],
                                           environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], timeoutSeconds: 20), result.succeeded,
              let answer = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any] else { return [] }
        return answer.compactMap { id, value -> [String: Any]? in
            guard var item = value as? [String: Any] else { return nil }
            if item["identifier"] == nil { item["identifier"] = id }
            return item
        }
    }
}
