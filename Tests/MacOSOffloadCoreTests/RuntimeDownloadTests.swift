import Foundation
import Testing
@testable import MacOSOffloadCore

/// What `simctl runtime list -j` says on a Mac with Xcode 27. One iPhone has a runtime of its own, with the same version.
private struct Runtime {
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

private struct DownloadLab {
    let config: StorageConfig
    let calls = LockedBox<[[String]]>([])
    var before: [Runtime] = [], after: [Runtime]?
    var sends: [String] = [], code: Int32 = 0, wholeImage = true

    init() throws { config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory()) }

    func download(_ version: String = "iOS 27.2", dryRun: Bool = false) throws -> String {
        let (calls, before, after, whole) = (calls, before, after, wholeImage)
        let runner = EngineRunner { _, arguments in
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

/// By version Apple's command takes the runtime of the one iPhone. By build number it takes the right one.
@Test func aRuntimeOnThisMacIsRequestedByItsBuildNumber() throws {
    var lab = try DownloadLab()
    lab.before = [.onePhone, Runtime(build: "24B114"), .normal, Runtime(build: "24K150", identifier: "tvOS-27-2", platform: "appletvsimulator"),
                  Runtime(build: "24A434", version: "27.0", identifier: "iOS-27-0"), Runtime(build: "24B9999", state: "Deleting")]
    lab.sends = ["24B8117"]
    #expect(try lab.download(dryRun: true).contains("-buildVersion 24B8117"))
    let text = try lab.download()
    #expect(lab.request.prefix(2) == ["-buildVersion", "24B8117"], "\(lab.request)")
    #expect(text.contains("24B8117.exportedBundle") && text.contains("runtime-import "), "\(text)")
}

@Test func theRuntimeOfOneIPhoneStopsADownloadByVersion() throws {
    var lab = try DownloadLab()
    lab.before = [.onePhone]
    for dryRun in [true, false] {
        let error = #expect(throws: CommandError.self) { try lab.download(dryRun: dryRun) }
        #expect(error?.message.contains("24B8117") == false, "a build of one version is no example for another")
        #expect(error?.message.contains("iOS-27-2-iPhone19-4") == true && error?.message.contains("simctl runtime delete ID-24B91016s") == true, "\(error?.message ?? "")")
    }
    #expect(lab.calls.value.isEmpty)
    // Another version is not affected, and a build number is what the user wants.
    for (version, request) in [("iOS 27.1", "27.1"), ("iOS 24B8117", "24B8117"), ("iOS 24B91016s", "24B91016s")] {
        var lab = try DownloadLab()
        (lab.before, lab.sends) = ([.onePhone], ["24B91016s"])
        if version == "iOS 27.1" { lab.sends = ["24A94425"] }
        _ = try lab.download(version)
        #expect(lab.request == ["-buildVersion", request, "-architectureVariant", "arm64"], "\(version): \(lab.request)")
    }
}

/// The Mac did not have it before, so nothing could be said in advance.
@Test func anotherRuntimeThanTheRequestedOneIsNotOffered() throws {
    var lab = try DownloadLab()
    (lab.after, lab.sends) = ([.onePhone], ["24B91016s"])
    let error = #expect(throws: CommandError.self) { try lab.download() }
    let text = error?.message ?? ""
    #expect(text.contains("iOS-27-2-iPhone19-4") && text.contains(lab.config.runtimeInstallers) && !text.contains("runtime-import"), "\(text)")

    // With both, only the right one is offered.
    var both = try DownloadLab()
    (both.after, both.sends) = ([.onePhone, .normal], ["24B8117", "24B91016s"])
    let done = try both.download()
    #expect(done.contains("24B8117.exportedBundle") && done.contains("only for a single device")
        && done.components(separatedBy: "runtime-import ").count == 2, "\(done)")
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

/// Apple numbers a beta from 5000 on, so it looks newer than the final version. Other final builds can end with a letter too.
@Test(arguments: [(["24D5034e", "24D60"], "24D60"), (["24D5034e", "24D254a"], "24D254a"), (["24D5034e"], "27.3")])
func theFinalRuntimeWinsOverItsBeta(_ builds: [String], _ wanted: String) throws {
    var lab = try DownloadLab()
    lab.before = builds.map { Runtime(build: $0, version: "27.3", identifier: "iOS-27-3") }
    lab.sends = ["24D60"]
    let text = try lab.download("iOS 27.3")
    #expect(lab.request.prefix(2) == ["-buildVersion", wanted], "\(lab.request)")
    #expect(text.contains("build 24D60"), "\(text)")
}
