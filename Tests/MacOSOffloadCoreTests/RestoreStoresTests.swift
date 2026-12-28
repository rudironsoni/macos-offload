import Foundation
import Testing
@testable import MacOSOffloadCore

private func put(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try "x".write(toFile: path, atomically: true, encoding: .utf8)
}

private func restore(_ world: ComponentWorld, only: [String]? = nil, leave: Bool = false, dryRun: Bool = false) throws -> [String] {
    try world.actions.restore(config: world.config, only: only, leaveOnSSD: leave, dryRun: dryRun, freeBytes: { _ in .max })
}

@Test func aRestoreThatLeavesToolFilesOnTheSSDNeedsAYes() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", "docker", "npm", "go"]))
    let root = world.config.root
    // Caches can be made again, so they never stop a restore.
    try put(root + "/Tools/npm/file")
    try put(root + "/Tools/go.noindex/build/file")
    _ = try restore(world, dryRun: true)

    try put(root + "/Tools/docker/Docker.raw")
    let plan = try restore(world, dryRun: true)
    #expect(plan.contains { $0.contains("docker") && $0.contains(root + "/Tools/docker") && $0.contains("--leave-on-ssd") })

    let error = #expect(throws: CommandError.self) { try restore(world) }
    #expect(error?.message.contains("docker (\(root)/Tools/docker)") == true && error?.message.contains("--leave-on-ssd") == true)
    #expect(error?.message.contains("npm") == false)
    #expect(world.attached == ["archives"] && world.saved()?.components?.contains("docker") == true)
    try MountOperation.requireClear(world.config)
    // Another component is not held back.
    _ = try restore(world, only: ["archives"])
    #expect(world.saved()?.components?.contains("docker") == true && world.attached.isEmpty)

    _ = try restore(world, leave: true)
    #expect(world.saved() == nil)
    #expect(FileManager.default.fileExists(atPath: root + "/Tools/docker/Docker.raw"))
}

@Test func aRestoreNamesEverythingElseThatStays() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "runtime-installers"]))
    try put(world.config.runtimeInstallers + "/iOS.dmg")
    try put(world.config.xcodeRoot + "/Xcode-26.app/Contents/Info.plist")
    let plan = try restore(world, dryRun: true)
    #expect(plan.contains { $0.contains("Runtime installers") && $0.contains(world.config.runtimeInstallers) })
    #expect(plan.contains { $0.contains(world.config.xcodeRoot + "/Xcode-26.app") })
    // Both can be downloaded again. They are named, and do not stop the restore.
    #expect(try !restore(world, only: ["archives"], dryRun: true).contains { $0.contains("Xcode-26.app") })
    _ = try restore(world)
    #expect(world.saved() == nil)
}
