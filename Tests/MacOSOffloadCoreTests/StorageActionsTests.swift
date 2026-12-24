import Foundation
import Testing
@testable import MacOSOffloadCore

@Test func mountSkipsAlreadyMountedDeviceStore() throws {
    let (config, _) = try engineFixture()
    let actions = StorageActions(
        runner: StubRunner(results: [
            "/usr/bin/hdiutil": ProcessResult(exitCode: 0,
                stdout: "image-path      : \(config.deviceStoreImage)\n/dev/disk7s1\tAPFS\t\(config.deviceMount)\n", stderr: ""),
            "/sbin/mount": ProcessResult(
                exitCode: 0,
                stdout: "/dev/disk7s1 on \(config.deviceMount) (apfs, local)\n",
                stderr: ""
            )
        ])
    )

    let plan = try actions.mount(.devices, config: config, dryRun: false)

    #expect(plan == ["already mounted \(config.deviceMount)"])
}

@Test func mountRequiresSparsebundleOutsideDryRun() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = StorageActions(runner: StubRunner(results: [:]))

    #expect(throws: CommandError.self) {
        _ = try actions.mount(.devices, config: config, dryRun: false)
    }
}

@Test func mountDryRunAllowsMissingSparsebundle() throws {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let actions = StorageActions(runner: StubRunner(results: [:]))

    let plan = try actions.mount(.devices, config: config, dryRun: true)

    #expect(plan.contains("mkdir -p /Users/rudi/Library/Developer/CoreSimulator"))
    #expect(plan.contains("/usr/sbin/diskutil image attach --mountPoint /Users/rudi/Library/Developer/CoreSimulator/Devices --nobrowse --mountOptions owners /Volumes/ExternalXcode/Xcode/CoreSimulator/DeviceSet.sparsebundle"))
}

@Test func systemLaunchdInstallRequiresRootOutsideDryRun() {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let actions = StorageActions(runner: StubRunner(results: [:]))

    #expect(throws: CommandError.self) {
        _ = try actions.installLaunchd(
            config: config,
            toolPath: "/opt/homebrew/bin/macos-offload",
            scope: .system,
            load: false,
            dryRun: false
        )
    }
}

@Test func userLaunchdInstallPlanDoesNotRequireRoot() throws {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let actions = StorageActions(runner: StubRunner(results: [:]))

    let plan = try actions.installLaunchd(
        config: config,
        toolPath: "/opt/homebrew/bin/macos-offload",
        scope: .user,
        load: true,
        dryRun: true
    )

    #expect(plan.contains("write /Users/rudi/Library/LaunchAgents/io.github.rudironsoni.macos-offload.mounts-user.plist"))
    #expect(plan.contains("launchctl bootstrap gui/\(getuid()) /Users/rudi/Library/LaunchAgents/io.github.rudironsoni.macos-offload.mounts-user.plist"))
}

@Test func uninstallLaunchdDryRunPlansBothScopes() throws {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let actions = StorageActions(runner: StubRunner(results: [:]))

    let plan = try actions.uninstallLaunchd(
        config: config,
        scope: .all,
        unload: true,
        dryRun: true
    )

    #expect(plan.contains("launchctl bootout gui/\(getuid()) /Users/rudi/Library/LaunchAgents/io.github.rudironsoni.macos-offload.device-store.plist || true"))
    #expect(plan.contains("rm -f /Users/rudi/Library/LaunchAgents/io.github.rudironsoni.macos-offload.device-store.plist"))
    #expect(plan.contains("launchctl bootout system /Library/LaunchDaemons/io.github.rudironsoni.macos-offload.caches.plist || true"))
    #expect(plan.contains("rm -f /Library/PrivilegedHelperTools/io.github.rudironsoni.macos-offload.mount-coresimulator-caches"))
}

@Test func systemLaunchdDryRunIsRetired() throws {
    let config = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")
    let actions = StorageActions(runner: StubRunner(results: [:]))

    #expect(throws: CommandError.self) {
        _ = try actions.installLaunchd(
            config: config,
            toolPath: "/opt/homebrew/bin/macos-offload",
            scope: .system,
            load: false,
            dryRun: true
        )
    }
}

private struct StubRunner: CommandRunning {
    let results: [String: ProcessResult]

    func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> ProcessResult {
        modernDiskImageHelp(executable, arguments) ?? results[executable] ?? ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}
