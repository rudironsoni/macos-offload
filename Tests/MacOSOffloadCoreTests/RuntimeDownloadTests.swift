import Foundation
import Testing
@testable import MacOSOffloadCore

/// What `simctl runtime list -j` says on a Mac with Xcode 27. One iPhone has a runtime of its own, with the same version.
private struct Runtime: Sendable {
    var build: String, version = "27.2", identifier = "iOS-27-2", platform = "iphonesimulator", state = "Ready"
    static let normal = Runtime(build: "24B8117")
    static let onePhone = Runtime(build: "24B91016s", identifier: "iOS-27-2-iPhone19-4")

    static func json(_ all: [Runtime]) -> String {
        "{" + all.map { """
        "ID-\($0.build)": {"identifier": "ID-\($0.build)", "build": "\($0.build)", "version": "\($0.version)", "state": "\($0.state)",
         "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.\($0.identifier)", "platformIdentifier": "com.apple.platform.\($0.platform)"}
        """ }.joined(separator: ",") + "}"
    }
}

/// Lines of Apple's public list, with the values of December 2026: platform, version, build, name, and its SDKs with what Apple says of each.
private struct Listed {
    var build: String, version = "27.2", platform = "iphoneos", name = "", sdks: [(String, String?)] = []

    static let iOS272 = [
        Listed(build: "24B5110a", name: " beta 4", sdks: [("24B91007", "preferred")]),
        Listed(build: "24B91011", name: " beta 4", sdks: [("24B91007", nil)]),
        Listed(build: "24B114", name: " Release Candidate", sdks: [("24B91013", "preferred")]),
        Listed(build: "24B91014", name: " Release Candidate", sdks: [("24B91013", nil)]),
        Listed(build: "24B8117", sdks: [("24B91015", "preferred")]),
        Listed(build: "24B91016s", sdks: [("24B91015", nil)]),
        Listed(build: "24K150", platform: "appletvos"),
        Listed(build: "24A434", version: "27.0", sdks: [("24A430", "preferred")]),
    ]

    static func plist(_ all: [Listed]) throws -> String {
        let list: [String: Any] = [
            "downloadables": all.map { ["platform": "com.apple.platform.\($0.platform)", "name": "iOS \($0.version)\($0.name) Simulator Runtime",
                                        "simulatorVersion": ["version": $0.version, "buildUpdate": $0.build]] },
            "sdkToSimulatorMappings": all.flatMap { one in one.sdks.map { sdk, affinity in
                ["sdkBuildUpdate": sdk, "simulatorBuildUpdate": one.build].merging(affinity.map { ["affinity": $0] } ?? [:]) { $1 }
            } },
        ]
        return String(decoding: try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0), as: UTF8.self)
    }
}

private struct DownloadLab {
    let config: StorageConfig
    let calls = LockedBox<[[String]]>([])
    var before: [Runtime] = [], after: [Runtime]?
    /// Nil is a list that cannot be read.
    var list: [Listed]? = Listed.iOS272
    var sends: [String] = [], code: Int32 = 0, wholeImage = true

    init() throws { config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory()) }

    func download(_ version: String = "iOS 27.2", dryRun: Bool = false) throws -> String {
        let (calls, before, after, whole) = (calls, before, after, wholeImage)
        let list = try list.map(Listed.plist)
        let runner = EngineRunner { path, arguments in
            if path == "/usr/bin/curl" { return ProcessResult(exitCode: list == nil ? 6 : 0, stdout: list ?? "", stderr: "") }
            if arguments == ["simctl", "runtime", "list", "-j"] {
                return ProcessResult(exitCode: 0, stdout: Runtime.json(calls.value.isEmpty ? before : after ?? before), stderr: "")
            }
            if arguments.last?.hasSuffix(".dmg") == true { return ProcessResult(exitCode: whole ? 0 : 1, stdout: "", stderr: "") }
            return nil
        }
        let (sends, code) = (sends, code)
        var tool = XcodesCompatibilityActions(runner: runner, environment: [:]) { _, arguments, _ in
            calls.update { $0.append(arguments) }
            for build in sends {
                let bundle = arguments[3] + "/iphonesimulator_27.2_\(build).exportedBundle"
                try FileManager.default.createDirectory(atPath: bundle + "/Restore", withIntermediateDirectories: true)
                try Data().write(to: URL(fileURLWithPath: bundle + "/Restore/Apple.dmg"))
                try PropertyListSerialization.data(fromPropertyList: ["MobileAssetProperties": ["Build": build, "SimulatorVersion": "27.2"]], format: .xml, options: 0)
                    .write(to: URL(fileURLWithPath: bundle + "/ExportedMetadata.plist"))
            }
            return code
        }
        tool.places = try placesWithAnXcode()
        return try tool.download(version, config: config, runtime: true, dryRun: dryRun, cache: config.home, freeBytes: { _ in .max }).joined(separator: "\n")
    }

    var request: [String] { Array((calls.value.first ?? []).dropFirst(4)) }
}

/// By version Apple's command takes the runtime of the one iPhone, also when this Mac has no runtime at all.
@Test(arguments: [[], [Runtime.onePhone], [.normal, .onePhone]]) private func theBuildOfTheNormalRuntimeComesFromApplesList(_ installed: [Runtime]) throws {
    var lab = try DownloadLab()
    (lab.before, lab.sends) = (installed, ["24B8117"])
    #expect(try lab.download(dryRun: true).contains("-buildVersion 24B8117"))
    let text = try lab.download()
    #expect(lab.request == ["-buildVersion", "24B8117", "-architectureVariant", "arm64"], "\(lab.request)")
    #expect(text.contains("24B8117.exportedBundle") && text.contains("runtime-import ") && text.contains("build 24B8117"), "\(text)")
}

@Test func theListAnswersForEachVersionAndPlatform() throws {
    let cases: [(String, [Listed], String)] = [
        ("tvOS 27.2", Listed.iOS272, "24K150"), ("iOS 27", Listed.iOS272, "24A434"), ("iOS 27.0", Listed.iOS272, "24A434"),
        // Apple numbers a beta from 5000 on, so it looks newer than the final version. Other final builds can end with a letter too.
        ("iOS 27.3", [Listed(build: "24C5049d", version: "27.3", name: " beta 2"), Listed(build: "24C64", version: "27.3")], "24C64"),
        ("iOS 26.4", [Listed(build: "23E244", version: "26.4"), Listed(build: "23E254a", version: "26.4"), Listed(build: "23E99", version: "26.4")], "23E254a"),
        ("iOS 27.3", [Listed(build: "24C5037i", version: "27.3", name: " beta"), Listed(build: "24C5049d", version: "27.3", name: " beta 2")], "24C5049d"),
        ("iOS 26.1", [Listed(build: "23B86", version: "26.1", sdks: [("23B77", "preferred")]), Listed(build: "23B90", version: "26.1", sdks: [("23B77", "unavailable")])], "23B86"),
        // The only one of its version is right, also when Apple prefers another version for that SDK.
        ("iOS 27.1", [Listed(build: "24A434", version: "27.0", sdks: [("24A94420", "preferred")]), Listed(build: "24A94425", version: "27.1", sdks: [("24A94420", nil)])], "24A94425"),
        // Not in the list, and a build number that the user gives.
        ("iOS 27.9", Listed.iOS272, "27.9"), ("iOS 24B91016s", Listed.iOS272, "24B91016s"),
    ]
    for (version, list, build) in cases {
        var lab = try DownloadLab()
        (lab.list, lab.sends) = (list, [build == "27.9" ? "24Z1" : build])
        _ = try lab.download(version)
        #expect(lab.request.prefix(2) == ["-buildVersion", build], "\(version): \(lab.request)")
    }
}

/// Without the list Apple decides, and what it sent is checked. To run the same again would not help.
@Test func anotherRuntimeThanTheRequestedOneIsNotOffered() throws {
    var lab = try DownloadLab()
    (lab.list, lab.after, lab.sends) = (nil, [.onePhone], ["24B91016s"])
    let error = #expect(throws: CommandError.self) { try lab.download() }
    let text = error?.message ?? ""
    #expect(lab.request.prefix(2) == ["-buildVersion", "27.2"])
    #expect(text.contains("24B91016s") && text.contains(lab.config.runtimeInstallers) && text.contains("runtime-download 'iOS BUILD'")
        && !text.contains("runtime-import") && !text.contains("run this again"), "\(text)")

    // With both, only the right one is offered.
    for list in [nil, Listed.iOS272] {
        var both = try DownloadLab()
        (both.list, both.after, both.sends) = (list, [.onePhone, .normal], ["24B8117", "24B91016s"])
        let done = try both.download()
        #expect(done.contains("24B8117.exportedBundle") && done.contains("Not what you asked for")
            && done.components(separatedBy: "runtime-import ").count == 2, "\(done)")
    }
}

/// Apple's command ends with 70 after a complete export when the runtime is on this Mac already.
@Test func aCompleteExportOfAnInstalledRuntimeIsNoFailure() throws {
    var lab = try DownloadLab()
    (lab.before, lab.sends, lab.code) = ([.normal], ["24B8117"], 70)
    #expect(try lab.download().contains("runtime-import "))
    // A part of an image, no image at all, and a download that was stopped.
    for (sends, code, whole) in [(["24B8117"], Int32(70), false), ([], 70, true), (["24B8117"], 130, true)] {
        var lab = try DownloadLab()
        (lab.before, lab.sends, lab.code, lab.wholeImage) = ([.normal], sends, code, whole)
        #expect(throws: (any Error).self, "\(sends) \(code) \(whole)") { try lab.download() }
    }
}
