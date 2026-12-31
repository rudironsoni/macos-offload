import Foundation
import Testing
@testable import MacOSOffloadCore

private extension ComponentWorld {
    func agent(grace: TimeInterval = 0, lockTimeout: TimeInterval = 180) -> AgentLifecycle {
        AgentLifecycle(config: config, actions: actions, flusher: MountFlusher(state: state, syncer: RecordingSyncer()), grace: grace,
                       lockTimeout: lockTimeout)
    }

    var alerts: [String] { runner.commands.filter { $0.hasPrefix("/usr/bin/osascript ") } }
    var disconnects: [String] { alerts.filter { $0.contains("SSD disconnected") } }

    func writeSettings(_ path: String, _ json: String) throws {
        let file = config.home + "/" + path
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try json.write(toFile: file, atomically: true, encoding: .utf8)
    }
}

// MARK: - the SSD goes away

@Test func anUnplugIsAnnouncedOncePerDisconnect() throws {
    let world = try installedWorld()
    let agent = world.agent()
    for round in 1...2 {
        try agent.reconcile()
        try world.unplug()
        for _ in 0..<3 { #expect(throws: CommandError.self) { try agent.reconcile() } }
        try agent.poll()
        #expect(world.disconnects.count == round)
        try world.plugIn()
    }
    #expect(world.disconnects.first?.contains("Builds and simulators stop until it is back.") == true)
    #expect(world.alerts.count == 2)
}

@Test func anUnplugThatAShimSawFirstIsStillAnnounced() throws {
    let world = try installedWorld()
    let agent = world.agent()
    try agent.reconcile()
    try world.unplug()
    #expect(throws: CommandError.self) { try world.actions.reconcileInstalled(config: world.config) }
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(world.disconnects.count == 1)
}

@Test func anEjectOfOursIsNotAnnounced() throws {
    let world = try installedWorld()
    let agent = world.agent()
    try agent.reconcile()
    try MountLifecycleFiles.write(snapshot: MountLifecycleSnapshot(state: .waitingForVolume, rootPath: world.config.root,
        volumeUUID: nil, mountedIDs: []), config: world.config, fileManager: .default)
    try world.unplug()
    for _ in 0..<2 { #expect(throws: CommandError.self) { try agent.reconcile() } }
    try? agent.sleep()
    #expect(throws: CommandError.self) { try agent.wake() }
    try agent.poll()
    #expect(world.disconnects.isEmpty)
}

@Test func wakeGivesTheDiskTimeBeforeItIsAnnounced() throws {
    let world = try installedWorld()
    let agent = world.agent(grace: 0.4)
    try agent.reconcile()
    Thread.sleep(forTimeInterval: 0.5)
    try agent.sleep()
    try world.unplug()
    try? agent.reconcile()
    #expect(world.disconnects.isEmpty) // Asleep.
    #expect(throws: CommandError.self) { try agent.wake() }
    try agent.poll()
    #expect(world.disconnects.isEmpty) // It can still be on its way.
    Thread.sleep(forTimeInterval: 0.5)
    try agent.poll()
    try agent.poll()
    #expect(world.disconnects.count == 1)
}

@Test func aDiskThatReturnsAfterWakeIsNeverAnnounced() throws {
    let world = try installedWorld()
    let agent = world.agent(grace: 0.4)
    try agent.reconcile()
    try agent.sleep()
    try world.unplug()
    #expect(throws: CommandError.self) { try agent.wake() }
    try world.plugIn()
    try agent.reconcile()
    Thread.sleep(forTimeInterval: 0.5)
    try agent.poll()
    #expect(world.alerts.isEmpty)
}

@Test func theAnnouncementNamesWhatElseRunsFromTheDisk() throws {
    let world = try installedWorld()
    let saved = try #require(world.saved())
    try MountLifecycleFiles.write(configuration: saved.with(components: ["archives", "jetbrains", "uv"], profile: nil),
                                  config: world.config, fileManager: .default)
    try world.writeSettings("Library/Group Containers/group.com.docker/settings-store.json", #"{"DataFolder":"\#(world.config.root)/Docker"}"#)
    try world.writeSettings(".orbstack/vmconfig.json", #"{"data_dir":"/Users/somewhere/else"}"#)
    let text = world.actions.disconnectedMessage(config: world.config, saved: try #require(world.saved()))
    #expect(text == "Builds and simulators stop until it is back. Also: JetBrains, Docker.")
}

// MARK: - refusals

@Test func anUnfinishedOperationIsAnnouncedWithTheCommandThatEndsIt() throws {
    let world = try installedWorld()
    let agent = world.agent()
    try Data().write(to: URL(fileURLWithPath: MountOperation.path(world.config)))
    for _ in 0..<2 { #expect(throws: CommandError.self) { try agent.reconcile() } }
    #expect(world.alerts.count == 1)
    #expect(world.alerts.first?.contains("macos-offload mounts recover --root \(world.config.root) --home \(world.config.home)") == true)
}

/// A held lock means that the journal belongs to an operation that still runs.
@Test func aRunningOperationIsNotCalledInterrupted() throws {
    let world = try installedWorld()
    try Data().write(to: URL(fileURLWithPath: MountOperation.path(world.config)))
    try MountLifecycleFiles.withLock(config: world.config, fileManager: .default) {
        // Another process, so nothing here may know that this one holds the lock.
        let done = DispatchSemaphore(value: 0)
        DispatchQueue(label: "other").async {
            let agent = world.agent(lockTimeout: 0.1)
            let error = #expect(throws: CommandError.self) { try agent.reconcile() }
            #expect(error?.message.contains("still running") == true)
            for checks in [world.check().checks, world.doctor().checks] {
                #expect(checks.contains { $0.detail?.contains("still running") == true })
                #expect(!checks.contains { $0.detail?.contains("interrupted") == true })
            }
            done.signal()
        }
        done.wait()
    }
    #expect(world.alerts.isEmpty)
    #expect(world.check().checks.contains { $0.detail?.contains("interrupted") == true })
    #expect(throws: CommandError.self) { try world.agent().reconcile() }
    #expect(world.alerts.count == 1 && world.alerts.first?.contains("mounts recover") == true)
}

@Test func aRefusalThatKeepsFoldersLockedIsAnnouncedOnce() throws {
    let world = try installedWorld()
    let agent = world.agent()
    // The folder became a link, which this tool never follows.
    world.detachAll()
    let path = world.config.mountArchivesMount
    // macOS 15 does not move a locked folder.
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".old")
    let error = #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(error?.exitCode == 78)
    #expect(world.alerts.count == 1)
    #expect(world.alerts.first?.contains("macos-offload mounts status --root \(world.config.root) --home \(world.config.home)") == true)
}

@Test func aBlockedDiskNamesPrivacyAndSecurityOnce() throws {
    let blocked = LockedBox(false)
    let world = try installedWorld { exe, args in
        blocked.value && args.contains("attach")
            ? ProcessResult(exitCode: 1, stdout: "", stderr: "diskutil: attach failed - Operation not permitted") : nil
    }
    let agent = world.agent()
    try agent.reconcile()
    world.detachAll()
    blocked.update { $0 = true }
    for _ in 0..<2 { #expect(throws: CommandError.self) { try agent.reconcile() } }
    #expect(world.alerts.count == 1)
    for text in [world.alerts.first, world.snapshot()?.lastError] {
        #expect(text?.contains("may be blocking") == true)
        #expect(text?.contains("System Settings > Privacy & Security") == true)
    }
    #expect(world.snapshot()?.lastError?.contains("Operation not permitted") == true)
}

// MARK: - macOS updates

@Test func theAgentAnnouncesAMacOSUpdateOnce() throws {
    let world = try installedWorld()
    AgentLifecycle.recordStart(world.config)
    #expect(DoctorRecord.build(world.config) == DoctorRecord.currentBuild)
    try DoctorRecord.write(world.config, build: "00A000")
    AgentLifecycle.recordStart(world.config)
    for _ in 0..<2 { try world.agent().reconcile() }
    #expect(world.alerts.count == 1)
    #expect(world.alerts.first?.contains("macos-offload doctor") == true)
    #expect(DoctorRecord.isOutdated(world.config))
}

@Test func theAgentLeavesNoRecordWithoutAnInstall() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    AgentLifecycle.recordStart(config)
    #expect(!FileManager.default.fileExists(atPath: config.applicationSupportDirectory))
}
