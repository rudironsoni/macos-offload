import Foundation
import Testing
@testable import MacOSOffloadCore

private let diskTests = ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"

/// Every tool with a mounted folder, and where the tool itself looks for it.
private let toolFolders = [
    "rustup": ".rustup", "jetbrains": "Library/Caches/JetBrains", "uv-python": ".local/share/uv/python",
    "mise": ".local/share/mise", "nvm": ".nvm", "android-sdk": "Library/Android/sdk", "android-avd": ".android/avd",
    "playwright": "Library/Caches/ms-playwright", "huggingface": ".cache/huggingface/hub", "ollama": ".ollama/models",
    "pnpm": "Library/pnpm/store", "colima": ".colima"
]
private let toolIDs = Components.all.map(\.id).filter { toolFolders[$0] != nil }

private func write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

private func used(_ path: String) throws -> Int64 { Int64(try #require(try StorageTransfer.info(path)).st_blocks) * 512 }

/// 20 GB long, with 3 MB of data at the start, in the middle and at the end.
private func writeVirtualDisk(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    #expect(FileManager.default.createFile(atPath: path, contents: nil))
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    let length: UInt64 = 20 << 30
    try file.truncate(atOffset: length)
    for offset in [0, length / 2 + 4096, length - 1_000_000] {
        try file.seek(toOffset: offset)
        try file.write(contentsOf: Data(repeating: 7, count: 1_000_000))
    }
    try file.close()
}

/// A disposable disk, so that the SSD and the home are two volumes as in real life.
private final class DisposableDisk {
    let folder: String
    let config: StorageConfig
    let actions: MountActions
    private let work: String
    private var disk: String { work + "/disk.sparseimage" }

    init(size: String = "40g") throws {
        work = try engineTemporaryDirectory()
        folder = work + "/SSD"
        config = StorageConfig(root: folder + "/offload", home: try engineTemporaryDirectory())
        actions = MountActions(runner: EngineProcessFilter(), reserve: SpaceReserve(freeBytes: { _ in 0 }))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try hdiutil("create", "-quiet", "-size", size, "-type", "SPARSE", "-fs", "APFS", "-volname", "OffloadTools", disk)
        try connect()
        try FileManager.default.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    }

    private func hdiutil(_ arguments: String...) throws {
        let result = try SystemCommandRunner().run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "hdiutil \(arguments.joined(separator: " ")): \(result.stderr)")
    }

    func connect() throws { try hdiutil("attach", "-quiet", "-nobrowse", "-owners", "on", "-mountpoint", folder, disk) }
    func pull() throws { try hdiutil("detach", "-force", folder) }

    func install(_ ids: [String], _ data: LocalDataPolicy = .migrate) throws -> [String] {
        try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(profile: .yolo, only: ids), localData: data)
    }

    func close() {
        for mount in ManagedMounts.catalogue(config: config)
        where (try? actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint)) == true {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
        if (try? actions.state.mounts().entry(at: folder)) != nil { try? hdiutil("detach", folder) }
        try? FileManager.default.removeItem(atPath: disk)
    }
}

/// Real commands, except that no program of this Mac is seen.
private struct EngineProcessFilter: CommandRunning {
    func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
        if executable == "/bin/ps" { return ProcessResult(exitCode: 0, stdout: "0 1 /sbin/launchd\n", stderr: "") }
        return try SystemCommandRunner().run(executable, arguments: arguments, environment: environment)
    }
}

// MARK: - the folders

@Test func everyToolIsMountedWhereItLooks() {
    let config = StorageConfig(root: "/Volumes/Disk", home: "/Users/someone")
    #expect(toolIDs.count == toolFolders.count)
    for (id, folder) in toolFolders {
        let mounts = Components.mounts(ids: [id], config: config)
        #expect(mounts.map(\.mountPoint) == ["/Users/someone/" + folder], "\(id)")
        #expect(mounts.allSatisfy { $0.imagePath.hasPrefix("/Volumes/Disk/Tools/") && $0.imagePath.hasSuffix(".sparsebundle") }, "\(id)")
        #expect(Components.component(id)?.tier == .yolo && !ToolStorage.all.contains { $0.id == id }, "\(id)")
    }
}

@Test(arguments: toolIDs)
func aToolFolderIsMadeAndLocked(id: String) throws {
    let world = try ComponentWorld()
    let fm = FileManager.default
    let mount = try #require(Components.mounts(ids: [id], config: world.config).first)
    let path = mount.mountPoint
    let request = ComponentRequest(profile: .yolo, only: [id])
    // The parent folders do not exist yet.
    _ = try world.install(request)
    #expect(world.attached == [id] && world.saved()?.components == [id])
    // The disk is away.
    world.detachAll()
    #expect(try enginePermissions(path) == 0o555)
    #expect(throws: (any Error).self) { try "stray".write(toFile: path + "/stray", atomically: false, encoding: .utf8) }
    #expect(throws: (any Error).self) { try fm.createDirectory(atPath: path + "/folder", withIntermediateDirectories: false) }
}

/// Only install looked at the folders above the mount.
@Test func aLinkAboveAToolFolderStopsTheAgent() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["mise"]))
    world.detachAll()
    let share = world.config.home + "/.local/share", elsewhere = try engineTemporaryDirectory()
    try FileManager.default.moveItem(atPath: share, toPath: elsewhere + "/share")
    try FileManager.default.createSymbolicLink(atPath: share, withDestinationPath: elsewhere + "/share")
    let error = #expect(throws: CommandError.self) { try world.actions.reconcile(config: world.config, dryRun: false) }
    #expect(error?.message.contains("symlink") == true)
    #expect(world.attached.isEmpty)
}

// MARK: - a folder that is the user's own link

@Test func yourOwnLinkIsLeftAsItIs() throws {
    let world = try ComponentWorld()
    let sdk = world.config.home + "/Library/Android/sdk", target = try engineTemporaryDirectory()
    try FileManager.default.createDirectory(atPath: (sdk as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: sdk, withDestinationPath: target)

    let named = #expect(throws: CommandError.self) { try world.install(ComponentRequest(profile: .yolo, only: ["pip", "android-sdk"])) }
    #expect(named?.exitCode == 78 && named?.message.contains(sdk) == true && named?.message.contains("your own link") == true)
    #expect(world.saved() == nil)

    for dryRun in [true, false] {
        let lines = try world.install(ComponentRequest(profile: .yolo, except: ["runtimes"]), dryRun: dryRun)
        #expect(lines.filter { $0.contains("android-sdk") }.count == 1, "\(lines)")
        #expect(ActionLogFormatter.messages(for: lines).contains { $0.contains("android-sdk") && $0.contains(target) })
    }
    #expect(world.attached.contains("android-avd") && !world.attached.contains("android-sdk"))
    #expect(world.saved()?.components?.contains("android-sdk") == false)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sdk) == target)
    // The agent has nothing to do with it.
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
}

/// The same when a folder above is a link.
@Test func aLinkedParentIsLeftAsItIs() throws {
    let world = try ComponentWorld()
    let target = try engineTemporaryDirectory()
    try FileManager.default.createSymbolicLink(atPath: world.config.home + "/.cache", withDestinationPath: target)
    let lines = try world.install(ComponentRequest(profile: .yolo, except: ["runtimes"]))
    #expect(lines.contains { $0.contains("huggingface") && $0.contains(".cache") })
    #expect(!world.attached.contains("huggingface") && world.attached.contains("ollama"))
}

@Test func aRunningToolRefusesTheMove() throws {
    let home = "/Users/someone"
    let cases = [
        ("colima", "/opt/homebrew/bin/limactl"), ("android-avd", home + "/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64"),
        ("android-avd", home + "/Library/Android/sdk/emulator/emulator"), ("android-sdk", home + "/Library/Android/sdk/platform-tools/adb"),
        ("mise", home + "/.local/share/mise/installs/node/24/bin/node"), ("nvm", home + "/.nvm/versions/node/v24/bin/node"),
        ("uv-python", "/opt/homebrew/bin/uv"), ("ollama", "/Applications/Ollama.app/Contents/Resources/ollama"),
        ("playwright", home + "/Library/Caches/ms-playwright/chromium-1/chrome")
    ]
    for (id, path) in cases {
        let runner = EngineRunner { exe, _ in exe == "/bin/ps" ? ProcessResult(exitCode: 0, stdout: "\(getuid()) 42 \(path)\n", stderr: "") : nil }
        let preparation = EjectPreparation(runner: runner)
        let error = #expect(throws: CommandError.self, "\(id) \(path)") { try preparation.requireIdleTools([id], home: home) }
        #expect(error?.exitCode == 75 && error?.message.contains("42") == true)
        try preparation.requireIdleTools(["archives", "docker"], home: home)
    }
}

// MARK: - backups

/// Only what can be built again. Real images, because the fake ones exist from the start.
@Test(.enabled(if: diskTests))
func onlyRebuildableImagesAreLeftOutOfBackups() throws {
    let disk = try DisposableDisk()
    defer { disk.close() }
    let rebuildable: Set<String> = ["derived-data", "device-support", "device-support-watchos", "previews", "test-devices"]
    let ids = Array(rebuildable) + ["devices", "archives", "rustup", "android-avd"]
    _ = try disk.install(ids)
    for mount in Components.mounts(ids: ids, config: disk.config) {
        let excluded = try URL(fileURLWithPath: mount.imagePath).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(excluded == rebuildable.contains(mount.id), "\(mount.id)")
    }
}

/// A virtual disk is long and mostly empty. Filling its holes could fill the SSD, and later the Mac.
@Test(.enabled(if: diskTests), arguments: ["colima", "android-avd"])
func aVirtualDiskStaysSparseOnTheWayThereAndBack(id: String) throws {
    let disk = try DisposableDisk(size: "8g")
    defer { disk.close() }
    let mount = try #require(Components.mounts(ids: [id], config: disk.config).first)
    let file = mount.mountPoint + "/vm/disk.img"
    try writeVirtualDisk(file)
    #expect(setxattr(file, "lab.note", "kept", 4, 0, 0) == 0)
    let original = mount.mountPoint + ".original"
    try FileManager.default.copyItem(atPath: mount.mountPoint, toPath: original)

    // 20 GB would not fit on this disk.
    _ = try disk.install([id])
    #expect(try disk.actions.state.attachments().contains(imagePath: mount.imagePath, mountedAt: mount.mountPoint))
    let token = try #require(FileManager.default.contentsOfDirectory(atPath: disk.config.mountUserBackupRoot).first)
    let backup = "\(disk.config.mountUserBackupRoot)/\(token)/\(id)/vm/disk.img"
    for path in [file, backup] {
        #expect(try used(path) < 50_000_000 && StorageTransfer.info(path)?.st_size == 20 << 30, "\(path)")
        #expect(getxattr(path, "lab.note", nil, 0, 0, 0) == 4)
    }
    _ = try disk.actions.restore(config: disk.config, dryRun: false)
    #expect(try used(file) < 50_000_000)
    #expect(FileManager.default.contentsEqual(atPath: file, andPath: original + "/vm/disk.img"))
}

/// Holes are skipped, so prove that data anywhere is still compared.
@Test func aChangeInAVirtualDiskIsNoticed() throws {
    let folder = try engineTemporaryDirectory()
    try writeVirtualDisk(folder + "/a/disk")
    let length: UInt64 = 20 << 30
    for (name, offset) in [("same", nil), ("start", 5), ("hole", length / 4), ("last", length - 1)] as [(String, UInt64?)] {
        try FileManager.default.copyItem(atPath: folder + "/a", toPath: folder + "/" + name)
        if let offset {
            let file = try FileHandle(forWritingTo: URL(fileURLWithPath: folder + "/\(name)/disk"))
            try file.seek(toOffset: offset)
            try file.write(contentsOf: Data([1]))
            try file.close()
            #expect(throws: CommandError.self, "\(name)") { try StorageTransfer.verify(folder + "/a", folder + "/" + name) }
            #expect(throws: CommandError.self, "\(name)") { try StorageTransfer.verify(folder + "/" + name, folder + "/a") }
        } else { try StorageTransfer.verify(folder + "/a", folder + "/" + name) }
        #expect(try StorageTransfer.isContained(folder + "/" + name, in: folder + "/a") == (offset == nil), "\(name)")
    }
}

/// The agent finds the disk gone. Every folder is empty and refuses files.
@Test(.enabled(if: diskTests))
func allToolFoldersStayEmptyWhileTheDiskIsAway() throws {
    let disk = try DisposableDisk()
    defer { disk.close() }
    let mounts = Components.mounts(ids: toolIDs, config: disk.config)
    for mount in mounts { try write("kept", to: mount.mountPoint + "/folder/marker") }
    _ = try disk.install(toolIDs)
    #expect(try MountFlusher().flush(config: disk.config).allSatisfy { $0.error == nil })
    try disk.pull()
    // The real runner, because only with that one the engine looks for dead mounts.
    let agent = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let end = Date().addingTimeInterval(60)
    while Date() < end {
        #expect(throws: CommandError.self) { try agent.reconcile(config: disk.config, dryRun: false) }
        let table = try disk.actions.state.mounts()
        if mounts.allSatisfy({ table.entry(at: $0.mountPoint) == nil }) { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    for mount in mounts {
        let path = mount.mountPoint
        #expect(try disk.actions.state.mounts().entry(at: path) == nil, "\(mount.id)")
        #expect(try enginePermissions(path) == 0o555 && FileManager.default.contentsOfDirectory(atPath: path).isEmpty, "\(mount.id)")
        #expect(throws: (any Error).self, "\(mount.id)") { try "stray".write(toFile: path + "/stray", atomically: false, encoding: .utf8) }
        #expect(throws: (any Error).self, "\(mount.id)") { try FileManager.default.createDirectory(atPath: path + "/new", withIntermediateDirectories: false) }
    }
    try disk.connect()
    _ = try agent.reconcile(config: disk.config, dryRun: false)
    for mount in mounts { #expect(try String(contentsOfFile: mount.mountPoint + "/folder/marker", encoding: .utf8) == "kept", "\(mount.id)") }
    _ = try disk.actions.restore(config: disk.config, dryRun: false)
    for mount in mounts {
        #expect(try String(contentsOfFile: mount.mountPoint + "/folder/marker", encoding: .utf8) == "kept", "\(mount.id)")
        #expect(try StorageTransfer.info(mount.mountPoint)?.st_dev == StorageTransfer.info(disk.config.home)?.st_dev, "\(mount.id)")
    }
}
