import Foundation
import Testing
@testable import MacOSOffloadCore

@Test func mountVerificationUserModeRunsToolSubcommandsAndCleansArtifacts() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let runner = VerificationRecordingRunner()
    var events: [String] = []

    try MountVerification(runner: runner).run(
        options: MountVerificationOptions(
            mode: .user,
            scratchRoot: scratchRoot,
            home: "/Users/rudi",
            toolPath: "/tmp/macos-offload"
        )
    ) { events.append($0) }

    #expect(runner.calls.map(\.arguments).contains { $0.starts(with: ["mounts", "install"]) && $0.contains("--dry-run") })
    #expect(runner.calls.map(\.arguments).contains { $0.starts(with: ["mounts", "install"]) && !$0.contains("--dry-run") })
    #expect(runner.calls.map(\.arguments).contains {
        $0.first == "doctor" && $0.contains("--skip-simctl")
            && value(after: "--home", in: $0) == value(after: "--root", in: $0).map { $0 + "/home" }
    })
    #expect(runner.calls.map(\.arguments).contains { $0.starts(with: ["mounts", "status"]) && $0.contains("--json") })
    #expect(runner.calls.map(\.arguments).contains { $0.starts(with: ["mounts", "uninstall"]) })
    #expect(events.contains("==> mount verification passed"))
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
}

@Test func mountVerificationRejectsUnsafeScratchRoot() throws {
    #expect(throws: CommandError.self) {
        try MountVerification(runner: VerificationRecordingRunner()).run(
            options: MountVerificationOptions(
                mode: .user,
                scratchRoot: "/Volumes",
                home: "/Users/rudi",
                toolPath: "/tmp/macos-offload"
            )
        ) { _ in }
    }
}

@Test func mountVerificationSystemModeRequiresExplicitGate() throws {
    let scratchRoot = try temporaryVerificationDirectory()

    #expect(throws: CommandError.self) {
        try MountVerification(runner: VerificationRecordingRunner()).run(
            options: MountVerificationOptions(
                mode: .system,
                scratchRoot: scratchRoot,
                home: "/Users/rudi",
                toolPath: "/tmp/macos-offload"
            )
        ) { _ in }
    }
}

@Test func mountVerificationE2ERequiresExplicitSimulatorDeletionGate() throws {
    let scratchRoot = try temporaryVerificationDirectory()

    #expect(throws: CommandError.self) {
        try MountVerification(runner: VerificationRecordingRunner()).run(
            options: MountVerificationOptions(
                mode: .e2e,
                scratchRoot: scratchRoot,
                home: "/Users/rudi",
                toolPath: "/tmp/macos-offload"
            )
        ) { _ in }
    }
}

private struct VerificationCall: Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]
}

private final class VerificationRecordingRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls: [VerificationCall] = []

    var calls: [VerificationCall] {
        lock.withLock {
            storedCalls
        }
    }

    func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> ProcessResult {
        lock.withLock {
            storedCalls.append(VerificationCall(executable: executable, arguments: arguments, environment: environment))
        }
        return ProcessResult(exitCode: 0, stdout: "ok\n", stderr: "")
    }
}

private func temporaryVerificationDirectory() throws -> String {
    let url = URL(fileURLWithPath: testFolder)
        .appendingPathComponent("macos-offload-verify-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
}

// MARK: - e2e safety guards

@Test func mountVerificationE2ERefusesWhenManagedPathContainsData() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let derivedData = "\(home)/Library/Developer/Xcode/DerivedData"
    try FileManager.default.createDirectory(atPath: "\(derivedData)/App-abc", withIntermediateDirectories: true)
    let runner = ScriptedVerificationRunner()

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
    }

    #expect(error?.message.contains(derivedData) == true)
    #expect(runner.toolCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: "\(derivedData)/App-abc"))
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
}

@Test func mountVerificationE2ERefusesWhenAnInstallExistsAndLeavesItsAgentAlone() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let config = StorageConfig(root: "/Volumes/Real", home: home)
    try FileManager.default.createDirectory(atPath: "\(home)/Library/LaunchAgents", withIntermediateDirectories: true)
    try Data("plist".utf8).write(to: URL(fileURLWithPath: config.mountUserLaunchAgentPath))
    let runner = ScriptedVerificationRunner()

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
    }

    #expect(error?.message.contains(config.mountUserLaunchAgentPath) == true)
    #expect(runner.toolCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: config.mountUserLaunchAgentPath))
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
}

@Test func mountVerificationE2ERefusesWhenLifecycleFilesExist() throws {
    for fileName in ["mounts.json", "mount-state.json", "mount-operation.json"] {
        let scratchRoot = try temporaryVerificationDirectory()
        let home = try temporaryVerificationDirectory()
        let config = StorageConfig(root: "/Volumes/Real", home: home)
        try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
        let path = "\(config.applicationSupportDirectory)/\(fileName)"
        try Data("{}".utf8).write(to: URL(fileURLWithPath: path))
        let runner = ScriptedVerificationRunner()

        #expect(throws: CommandError.self) {
            try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
        }
        #expect(runner.toolCalls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
    }
}

@Test func mountVerificationE2ERefusesWhenAManagedPathIsMountedOrMountCheckFails() throws {
    let home = try temporaryVerificationDirectory()
    let devices = "\(home)/Library/Developer/CoreSimulator/Devices"
    let mounted = ProcessResult(
        exitCode: 0,
        stdout: "/dev/disk9s1 on \(devices) (apfs, local, nodev, nosuid, journaled, nobrowse)\n",
        stderr: ""
    )
    let failed = ProcessResult(exitCode: 1, stdout: "", stderr: "mount: boom")

    for result in [mounted, failed] {
        let scratchRoot = try temporaryVerificationDirectory()
        let runner = ScriptedVerificationRunner { executable, _ in
            executable == "/sbin/mount" ? result : nil
        }
        #expect(throws: CommandError.self) {
            try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
        }
        #expect(runner.toolCalls.isEmpty)
        #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
    }
}

@Test func mountVerificationE2ERefusesWhenManagedPathIsASymlink() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let target = try temporaryVerificationDirectory()
    try FileManager.default.createDirectory(atPath: "\(home)/Library/Developer/Xcode", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(home)/Library/Developer/Xcode/Archives", withDestinationPath: target)
    let runner = ScriptedVerificationRunner()

    #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
    }
    #expect(runner.toolCalls.isEmpty)
}

@Test func mountVerificationE2EOnACleanHomeRunsAndRemovesOnlyTheMountsJSONItCreated() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { _, arguments in
        if arguments.starts(with: ["mounts", "install"]), let root = value(after: "--root", in: arguments) {
            let config = StorageConfig(root: root, home: home)
            try? MountLifecycleFiles.write(
                configuration: MountConfiguration(rootPath: config.root, volumeUUID: "UUID"),
                config: config,
                fileManager: .default
            )
            try? MountLifecycleFiles.write(
                snapshot: MountLifecycleSnapshot(state: .ready, rootPath: config.root, volumeUUID: "UUID", mountedIDs: []),
                config: config,
                fileManager: .default
            )
        }
        return nil
    }
    var events: [String] = []

    try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { events.append($0) }

    let config = StorageConfig(root: "/unused", home: home)
    #expect(events.contains("==> mount verification passed"))
    #expect(!FileManager.default.fileExists(atPath: config.mountConfigurationPath))
    #expect(!FileManager.default.fileExists(atPath: config.mountStatePath))
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
}

@Test func mountVerificationE2ELeavesAMountsJSONThatPointsElsewhere() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let other = StorageConfig(root: "/Volumes/Other", home: home)
    let runner = ScriptedVerificationRunner { _, arguments in
        if arguments.starts(with: ["mounts", "install"]) {
            try? MountLifecycleFiles.write(
                configuration: MountConfiguration(rootPath: other.root, volumeUUID: "UUID"),
                config: other,
                fileManager: .default
            )
        }
        return nil
    }

    #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
    }
    #expect(try MountLifecycleFiles.loadConfiguration(config: other, fileManager: .default)?.rootPath == other.root)
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).count == 1)
}

@Test func mountVerificationE2ELeavesAMountStateThatPointsElsewhereOrCannotBeRead() throws {
    for foreign in [true, false] {
        let scratchRoot = try temporaryVerificationDirectory()
        let home = try temporaryVerificationDirectory()
        let other = StorageConfig(root: "/Volumes/Other", home: home)
        let runner = ScriptedVerificationRunner { _, arguments in
            if arguments.starts(with: ["mounts", "install"]) {
                if foreign {
                    try? MountLifecycleFiles.write(
                        snapshot: MountLifecycleSnapshot(state: .ready, rootPath: other.root, volumeUUID: "UUID", mountedIDs: []),
                        config: other,
                        fileManager: .default
                    )
                } else {
                    try? FileManager.default.createDirectory(atPath: other.applicationSupportDirectory, withIntermediateDirectories: true)
                    try? Data("not json".utf8).write(to: URL(fileURLWithPath: other.mountStatePath))
                }
            }
            return nil
        }

        #expect(throws: CommandError.self) {
            try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
        }
        #expect(FileManager.default.fileExists(atPath: other.mountStatePath))
        #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).count == 1)
    }
}

@Test func mountVerificationE2EKeepsItsLifecycleFilesWhenTheScratchRootIsKept() throws {
    // Three ways the run can end dirty: uninstall fails, an image is still attached,
    // or the agent is still loaded although uninstall exited 0.
    for scenario in ["uninstall-fails", "image-attached", "agent-loaded"] {
        let scratchRoot = try temporaryVerificationDirectory()
        let home = try temporaryVerificationDirectory()
        let label = StorageConfig(root: "/unused", home: home).mountUserLaunchAgentLabel
        let installed = LockedFlag()
        let runner = ScriptedVerificationRunner { executable, arguments in
            if arguments.starts(with: ["mounts", "install"]), let root = value(after: "--root", in: arguments) {
                let config = StorageConfig(root: root, home: home)
                try? MountLifecycleFiles.write(
                    configuration: MountConfiguration(rootPath: config.root, volumeUUID: "UUID"),
                    config: config,
                    fileManager: .default
                )
                try? MountLifecycleFiles.write(
                    snapshot: MountLifecycleSnapshot(state: .ready, rootPath: config.root, volumeUUID: "UUID", mountedIDs: []),
                    config: config,
                    fileManager: .default
                )
                installed.set()
            }
            if scenario == "uninstall-fails", arguments.starts(with: ["mounts", "uninstall"]) {
                return ProcessResult(exitCode: 75, stdout: "", stderr: "busy")
            }
            if scenario == "image-attached", executable == "/usr/bin/hdiutil" {
                let root = (try? FileManager.default.contentsOfDirectory(atPath: scratchRoot).first).map { "\(scratchRoot)/\($0)" } ?? scratchRoot
                return ProcessResult(exitCode: 0, stdout: "image-path      : \(root)/a.sparsebundle\n", stderr: "")
            }
            if scenario == "agent-loaded", executable == "/bin/launchctl", installed.isSet, arguments.last?.hasSuffix(label) == true {
                return ProcessResult(exitCode: 0, stdout: "gui/501/\(label) = {\n}\n", stderr: "")
            }
            return nil
        }
        var events: [String] = []

        let error = #expect(throws: CommandError.self) {
            try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { events.append($0) }
        }

        let config = StorageConfig(root: "/unused", home: home)
        #expect(FileManager.default.fileExists(atPath: config.mountConfigurationPath), "\(scenario)")
        #expect(FileManager.default.fileExists(atPath: config.mountStatePath), "\(scenario)")
        #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).count == 1, "\(scenario)")
        #expect(error?.message.contains("Nothing was deleted") == false)
        #expect(!events.contains { $0.contains("==> removed") }, "\(scenario)")
    }
}

@Test func mountVerificationE2ERemovesItsLifecycleFilesAfterAFailedStepAndACleanUninstall() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { executable, arguments in
        if arguments.starts(with: ["mounts", "install"]), let root = value(after: "--root", in: arguments) {
            let config = StorageConfig(root: root, home: home)
            try? MountLifecycleFiles.write(
                configuration: MountConfiguration(rootPath: config.root, volumeUUID: "UUID"),
                config: config,
                fileManager: .default
            )
        }
        return executable == "/usr/bin/xcodebuild" ? ProcessResult(exitCode: 65, stdout: "", stderr: "xcodebuild broke") : nil
    }

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
    }

    #expect(error?.message == "xcodebuild broke")
    #expect(runner.toolCalls.filter { $0.arguments.starts(with: ["mounts", "uninstall"]) }.count == 1)
    #expect(!FileManager.default.fileExists(atPath: StorageConfig(root: "/unused", home: home).mountConfigurationPath))
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty)
}

@Test func mountVerificationE2ERefusesWhenAnAgentIsLoadedOrALegacyAgentExists() throws {
    for scenario in ["loaded", "legacy-plist", "launchctl-throws"] {
        let scratchRoot = try temporaryVerificationDirectory()
        let home = try temporaryVerificationDirectory()
        let config = StorageConfig(root: "/unused", home: home)
        if scenario == "legacy-plist" {
            try FileManager.default.createDirectory(atPath: "\(home)/Library/LaunchAgents", withIntermediateDirectories: true)
            try Data("plist".utf8).write(to: URL(fileURLWithPath: config.userLaunchAgentPath))
        }
        let runner = ScriptedVerificationRunner(
            thrower: { executable, _ in scenario == "launchctl-throws" && executable == "/bin/launchctl" },
            handler: { executable, arguments in
                guard scenario == "loaded", executable == "/bin/launchctl",
                      arguments.last?.hasSuffix(config.mountUserLaunchAgentLabel) == true else {
                    return nil
                }
                return ProcessResult(exitCode: 0, stdout: "gui/501/\(config.mountUserLaunchAgentLabel) = {\n}\n", stderr: "")
            }
        )

        #expect(throws: CommandError.self, "\(scenario)") {
            try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { _ in }
        }
        #expect(runner.toolCalls.isEmpty, "\(scenario)")
        #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).isEmpty, "\(scenario)")
    }
}

@Test func mountVerificationRefusesOrKeepsWhenSystemToolsCannotRun() throws {
    // mount cannot run: e2e refuses. hdiutil cannot run: the scratch root is kept.
    let home = try temporaryVerificationDirectory()
    let e2eScratch = try temporaryVerificationDirectory()
    let mountThrows = ScriptedVerificationRunner(thrower: { executable, _ in executable == "/sbin/mount" }, handler: { _, _ in nil })
    #expect(throws: CommandError.self) {
        try MountVerification(runner: mountThrows).run(options: e2eOptions(scratchRoot: e2eScratch, home: home)) { _ in }
    }
    #expect(mountThrows.toolCalls.isEmpty)

    let userScratch = try temporaryVerificationDirectory()
    let hdiutilThrows = ScriptedVerificationRunner(thrower: { executable, _ in executable == "/usr/bin/hdiutil" }, handler: { _, _ in nil })
    #expect(throws: CommandError.self) {
        try MountVerification(runner: hdiutilThrows).run(
            options: MountVerificationOptions(mode: .user, scratchRoot: userScratch, home: "/Users/rudi", toolPath: "/tmp/macos-offload")
        ) { _ in }
    }
    #expect((try FileManager.default.contentsOfDirectory(atPath: userScratch)).count == 1)
}

@Test func preReleaseVerificationRefusesCleanupEvenForEmptyBackupTree() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { _, arguments in
        if arguments.starts(with: ["mounts", "install"]), !arguments.contains("--dry-run"), let root = value(after: "--root", in: arguments) {
            try? FileManager.default.createDirectory(atPath: "\(root)/Xcode/UserBackups/mounts/20260101/archives", withIntermediateDirectories: true)
        }
        return nil
    }

    #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(
            options: MountVerificationOptions(mode: .user, scratchRoot: scratchRoot, home: try temporaryVerificationDirectory(),
                                              toolPath: "/tmp/macos-offload", keepArtifacts: true)
        ) { _ in }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratchRoot).count == 1)
}

@Test func hdiutilImagePathsListsOnlyAttachedImagesInsideTheDirectory() {
    let output = """
    framework       : 671.100.2
    driver          : 671.100.2
    ================================================
    image-path      : /Volumes/Other/Elsewhere.sparsebundle
    /dev/disk8\tGUID_partition_scheme\t
    ================================================
    image-path      : /Volumes/SSD/verify-1/Xcode/Devices.sparsebundle
    /dev/disk9\tGUID_partition_scheme\t
    ================================================
    image-path      : /Volumes/SSD/verify-10/Xcode/Devices.sparsebundle
    ================================================
    image-path      : /Volumes/SSD/verify-1/Xcode/Archives.sparsebundle
    """

    #expect(TextParsers.hdiutilImagePaths(under: "/Volumes/SSD/verify-1", in: output) == [
        "/Volumes/SSD/verify-1/Xcode/Devices.sparsebundle",
        "/Volumes/SSD/verify-1/Xcode/Archives.sparsebundle"
    ])
    #expect(TextParsers.hdiutilImagePaths(under: "/Volumes/SSD/verify-1", in: "ok\n").isEmpty)
}

// MARK: - cleanup guards

@Test func mountVerificationKeepsScratchRootThatContainsUserBackups() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { _, arguments in
        if arguments.starts(with: ["mounts", "install"]), let root = value(after: "--root", in: arguments) {
            let backup = "\(StorageConfig(root: root, home: home).mountUserBackupRoot)/20260101/archives"
            try? FileManager.default.createDirectory(atPath: backup, withIntermediateDirectories: true)
            try? Data("precious".utf8).write(to: URL(fileURLWithPath: "\(backup)/App.xcarchive"))
        }
        return nil
    }
    var events: [String] = []

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratchRoot, home: home)) { events.append($0) }
    }

    let kept = try FileManager.default.contentsOfDirectory(atPath: scratchRoot)
    #expect(kept.count == 1)
    let root = "\(scratchRoot)/\(kept.first ?? "")"
    #expect(FileManager.default.fileExists(atPath: "\(root)/Xcode/UserBackups/mounts/20260101/archives/App.xcarchive"))
    #expect(error?.exitCode != 0)
    #expect(error?.message.contains(root) == true)
    #expect(events.contains { $0.contains("keeping") && $0.contains(root) })
    #expect(!events.contains("==> mount verification passed"))
}

@Test func mountVerificationKeepsScratchRootWhileImagesAreAttachedOrUnknown() throws {
    let attached: @Sendable (String) -> ProcessResult = { root in
        ProcessResult(
            exitCode: 0,
            stdout: "image-path      : \(root)/Xcode/XcodeDefaults/Archives.sparsebundle\n/dev/disk9\tGUID_partition_scheme\t\n",
            stderr: ""
        )
    }
    let unknown: @Sendable (String) -> ProcessResult = { _ in ProcessResult(exitCode: 1, stdout: "", stderr: "hdiutil: boom") }

    for hdiutilResult in [attached, unknown] {
        let scratchRoot = try temporaryVerificationDirectory()
        let runner = ScriptedVerificationRunner { executable, arguments in
            guard executable == "/usr/bin/hdiutil", arguments.first == "info" else {
                return nil
            }
            let root = (try? FileManager.default.contentsOfDirectory(atPath: scratchRoot).first).map { "\(scratchRoot)/\($0)" } ?? scratchRoot
            return hdiutilResult(root)
        }

        let error = #expect(throws: CommandError.self) {
            try MountVerification(runner: runner).run(
                options: MountVerificationOptions(mode: .user, scratchRoot: scratchRoot, home: "/Users/rudi", toolPath: "/tmp/macos-offload")
            ) { _ in }
        }
        #expect(error?.exitCode != 0)
        #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).count == 1)
    }
}

@Test func mountVerificationKeepsScratchRootWhenUninstallFails() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { _, arguments in
        arguments.starts(with: ["mounts", "uninstall"])
            ? ProcessResult(exitCode: 75, stdout: "", stderr: "refusing to detach mount")
            : nil
    }
    var events: [String] = []

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(
            options: MountVerificationOptions(mode: .user, scratchRoot: scratchRoot, home: "/Users/rudi", toolPath: "/tmp/macos-offload")
        ) { events.append($0) }
    }

    #expect(error?.exitCode != 0)
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).count == 1)
    #expect(events.contains { $0.contains("keeping") })
    #expect(runner.toolCalls.filter { $0.arguments.starts(with: ["mounts", "uninstall"]) }.count == 1)
}

@Test func mountVerificationKeepsScratchRootWhenInstallFailsAndCleanupUninstallFails() throws {
    let scratchRoot = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { _, arguments in
        if arguments.starts(with: ["mounts", "install"]), !arguments.contains("--dry-run") {
            return ProcessResult(exitCode: 69, stdout: "", stderr: "primary boom")
        }
        if arguments.starts(with: ["mounts", "uninstall"]) {
            return ProcessResult(exitCode: 75, stdout: "", stderr: "uninstall failed")
        }
        return nil
    }

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(
            options: MountVerificationOptions(mode: .user, scratchRoot: scratchRoot, home: "/Users/rudi", toolPath: "/tmp/macos-offload")
        ) { _ in }
    }

    #expect(error?.message.contains("primary boom") == true)
    #expect(error?.exitCode == 69)
    #expect(runner.toolCalls.filter { $0.arguments.starts(with: ["mounts", "uninstall"]) }.count == 1)
    #expect((try FileManager.default.contentsOfDirectory(atPath: scratchRoot)).count == 1)
}

private func e2eOptions(scratchRoot: String, home: String) -> MountVerificationOptions {
    MountVerificationOptions(
        mode: .e2e,
        scratchRoot: scratchRoot,
        home: home,
        toolPath: "/tmp/macos-offload",
        allowSimDelete: true
    )
}

private func value(after option: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
        return nil
    }
    return arguments[index + 1]
}

private final class ScriptedVerificationRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls: [VerificationCall] = []
    private let handler: @Sendable (String, [String]) -> ProcessResult?
    private let thrower: @Sendable (String, [String]) -> Bool

    init(handler: @escaping @Sendable (String, [String]) -> ProcessResult? = { _, _ in nil }) {
        self.thrower = { _, _ in false }
        self.handler = handler
    }

    init(
        thrower: @escaping @Sendable (String, [String]) -> Bool,
        handler: @escaping @Sendable (String, [String]) -> ProcessResult? = { _, _ in nil }
    ) {
        self.thrower = thrower
        self.handler = handler
    }

    var calls: [VerificationCall] {
        lock.withLock { storedCalls }
    }

    var toolCalls: [VerificationCall] {
        calls.filter { $0.executable == "/tmp/macos-offload" }
    }

    func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> ProcessResult {
        lock.withLock {
            storedCalls.append(VerificationCall(executable: executable, arguments: arguments, environment: environment))
        }
        if thrower(executable, arguments) {
            throw CommandError("cannot run \(executable)", exitCode: 71)
        }
        return handler(executable, arguments) ?? ProcessResult(exitCode: executable == "/bin/launchctl" ? 113 : 0, stdout: "ok\n", stderr: "")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Test(arguments: ["unexpected-status", "settings", "launcher", "cargo-launcher", "linked-parent"])
func preReleaseVerificationRejectsUncertainSessionAndExistingSettings(_ scenario: String) throws {
    let scratch = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let config = StorageConfig(root: scratch, home: home)
    let runner = ScriptedVerificationRunner { exe, _ in
        if exe == "/bin/launchctl" {
            return ProcessResult(exitCode: scenario == "unexpected-status" ? 5 : 113, stdout: "", stderr: "")
        }
        return nil
    }
    if scenario == "settings" || scenario == "launcher" {
        let path = scenario == "settings" ? config.applicationSupportDirectory + "/xcodes-settings.json" : home + "/.local/bin/brew"
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: path))
    }
    if scenario == "cargo-launcher" {
        try FileManager.default.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try "#!/bin/zsh -f\n# macos-offload-tool: /tmp/macos-offload\n".write(toFile: home + "/.local/bin/cargo", atomically: true, encoding: .utf8)
    }
    if scenario == "linked-parent" {
        try FileManager.default.createSymbolicLink(atPath: home + "/Library", withDestinationPath: try temporaryVerificationDirectory())
    }
    #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: e2eOptions(scratchRoot: scratch, home: home)) { _ in }
    }
    #expect(runner.toolCalls.isEmpty)
}

@Test func preReleaseVerificationKeepsRootWithForeignMount() throws {
    let scratch = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { exe, _ in
        if exe == "/sbin/mount", let dir = try? FileManager.default.contentsOfDirectory(atPath: scratch).first {
            return ProcessResult(exitCode: 0, stdout: "/dev/disk919s1 on \(scratch)/\(dir)/data (apfs, local)\n", stderr: "")
        }
        return nil
    }
    #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: MountVerificationOptions(
            mode: .user, scratchRoot: scratch, home: home, toolPath: "/tmp/macos-offload")) { _ in }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch).count == 1)
}

@Test func preReleaseVerificationRejectsReplacedScratchDirectory() throws {
    let scratch = try temporaryVerificationDirectory()
    let home = try temporaryVerificationDirectory()
    let runner = ScriptedVerificationRunner { _, args in
        if args.starts(with: ["mounts", "uninstall"]), let root = value(after: "--root", in: args) {
            try? FileManager.default.moveItem(atPath: root, toPath: root + ".old")
            try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        }
        return nil
    }
    #expect(throws: CommandError.self) {
        try MountVerification(runner: runner).run(options: MountVerificationOptions(
            mode: .user, scratchRoot: scratch, home: home, toolPath: "/tmp/macos-offload", keepArtifacts: true)) { _ in }
    }
}
