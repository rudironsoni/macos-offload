import Foundation

/// The public list from which Xcode takes its simulator runtimes. It says which build of a version is the
/// normal one. By version alone, Apple's command can take the build that only one iPhone has.
struct AppleRuntimeList: Decodable {
    static let address = "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex"

    struct Runtime: Decodable {
        struct Version: Decodable { let version: String, buildUpdate: String }
        let platform: String, name: String, simulatorVersion: Version
        var build: String { simulatorVersion.buildUpdate }

        /// A final runtime wins, then a release candidate, then a beta, whose build number is often the highest.
        var maturity: Int { name.contains(" beta") ? 0 : name.contains(" Release Candidate") ? 1 : 2 }
    }

    /// Which runtimes fit an SDK. When more than one does, Apple marks the normal one as preferred.
    struct Mapping: Decodable { let sdkBuildUpdate: String, simulatorBuildUpdate: String, affinity: String? }

    let downloadables: [Runtime], sdkToSimulatorMappings: [Mapping]

    init(_ text: String) throws { self = try PropertyListDecoder().decode(Self.self, from: Data(text.utf8)) }

    /// Nil when the list does not have this version.
    func normalBuild(platform: String, version: String) -> String? {
        let names = ["iOS": "iphoneos", "tvOS": "appletvos", "watchOS": "watchos", "visionOS": "xros"]
        func short(_ version: String) -> String { version.hasSuffix(".0") ? String(version.dropLast(2)) : version }
        let same = downloadables.filter {
            $0.platform == "com.apple.platform.\(names[platform] ?? "")" && short($0.simulatorVersion.version) == short(version)
        }
        let builds = Set(same.map(\.build))
        let mappings = sdkToSimulatorMappings.filter { builds.contains($0.simulatorBuildUpdate) }
        let preferred = mappings.filter { $0.affinity == "preferred" }
        let normal = same.filter { runtime in
            let own = mappings.filter { $0.simulatorBuildUpdate == runtime.build }
            guard !own.contains(where: { $0.affinity == "unavailable" }) else { return false }
            return preferred.contains { $0.simulatorBuildUpdate == runtime.build }
                || !preferred.contains { better in own.contains { $0.sdkBuildUpdate == better.sdkBuildUpdate } }
        }
        return (normal.isEmpty ? same : normal).max {
            $0.maturity != $1.maturity ? $0.maturity < $1.maturity : $0.build.compare($1.build, options: .numeric) == .orderedAscending
        }?.build
    }
}
