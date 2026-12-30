import Foundation
import Testing
@testable import MacOSOffloadCore

struct Seen: Sendable {
    /// pid, uid, path as `ps` prints it.
    var processes: [(Int, String)] = [(111, "/bin/test")]
    /// pid, then "fd flags path" of its files on the disk.
    var files: [(Int, [String])] = []
    var arguments: [Int: String] = [:]
    var lsofExit: Int32 = 1
    var ejects: [ProcessResult] = []
    var node = "/dev/disk987s1"
    var ignoresTerm = false
    /// Mount points of other volumes on the same physical disk.
    var siblings: [String] = []
    /// Asked at the moment of `diskutil eject`.
    var onEject: @Sendable () -> Void = {}
}

/// A world whose SSD passes the checks of an eject, with the processes and open files of `seen`.
func ejectWorld(_ seen: LockedBox<Seen>, components: [String] = ["archives"]) throws -> ComponentWorld {
    let root = LockedBox("")
    let world = try ComponentWorld { exe, args in
        if args.starts(with: ["info", "-plist"]) {
            let info: [String: Any] = ["Internal": false, "VolumeUUID": "local:" + root.value, "MountPoint": root.value, "DeviceNode": seen.value.node,
                                       "APFSPhysicalStores": [["APFSPhysicalStore": "disk986s2"]]]
            let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            return ProcessResult(exitCode: 0, stdout: String(decoding: data ?? Data(), as: UTF8.self), stderr: "")
        }
        if exe == "/bin/ps", let pid = args.last.flatMap({ Int($0) }) {
            return ProcessResult(exitCode: 0, stdout: seen.value.arguments[pid] ?? "", stderr: "")
        }
        if exe == "/bin/ps" {
            return ProcessResult(exitCode: 0, stdout: seen.value.processes.map { "\(getuid()) \($0.0) \($0.1)" }.joined(separator: "\n"), stderr: "")
        }
        if exe == "/bin/kill", let pid = args.last.flatMap({ Int($0) }) {
            seen.update { if !$0.ignoresTerm { $0.processes.removeAll { $0.0 == pid } } }
            return nil
        }
        if exe == "/usr/sbin/lsof" {
            var lines: [String] = []
            for (pid, files) in seen.value.files {
                lines += ["p\(pid)", "cshort", "u\(getuid())"]
                for file in files {
                    let parts = file.split(separator: " ", maxSplits: 2).map(String.init)
                    lines += ["f" + parts[0], "ar", "G\(parts[1]);0x0", "n" + parts[2]]
                }
            }
            return ProcessResult(exitCode: seen.value.lsofExit, stdout: lines.joined(separator: "\n"), stderr: "")
        }
        if args == ["eject", "/dev/disk987s1"] { seen.value.onEject() }
        if args == ["eject", "/dev/disk987s1"], !seen.value.ejects.isEmpty {
            let next = seen.value.ejects[0]
            seen.update { $0.ejects.removeFirst() }
            return next
        }
        return nil
    }
    root.update { $0 = world.config.root }
    world.diskSiblings = { _, _ in
        seen.value.siblings.map { MountEntry(device: "/dev/disk988s1", mountPoint: $0, fileSystem: "apfs", ownersIgnored: false) }
    }
    _ = try world.install(ComponentRequest(profile: .yolo, only: components))
    return world
}

extension ComponentWorld {
    /// Commands that stop or detach something.
    var changes: [String] { runner.commands.filter { $0.contains("shutdown") || $0.contains("/bin/kill") || $0.contains("diskutil eject") } }
    func eject(dryRun: Bool = false) throws -> [String] { try actions.eject(config: config, dryRun: dryRun) }
}

@Test func ejectNamesWhatKeepsTheDiskInUseBeforeItStopsAnything() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen)
    let root = world.config.root
    seen.update {
        $0.processes = [(20, "-zsh"), (21, "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"),
                        (22, "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"),
                        (23, "/opt/jdk/bin/java"), (24, "/opt/jdk/bin/java")]
        $0.files = [(20, ["cwd 0x1 \(root)/src"]), (21, ["12 0x1 \(root)/a"]), (22, ["9 0x1 \(root)/b"]),
                    (23, ["5 0x1 \(root)/c"]), (24, ["5 0x1 \(root)/d"])]
        $0.arguments = [23: "java -Dsecret=hunter2 org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.1", 24: "java -jar secret.jar"]
    }
    let error = try #require(#expect(throws: CommandError.self) { try world.eject() })
    #expect(error.exitCode == 75)
    #expect(error.message.contains("cd out of it or close it: zsh (PID 20)"))
    #expect(error.message.contains("quit it: Visual Studio Code (PID 21)"))
    #expect(!error.message.contains("Code Helper"))
    #expect(error.message.contains("run gradle --stop: Gradle daemon (PID 23)"))
    #expect(error.message.contains("quit it: java (PID 24)"))
    #expect(!error.message.contains("secret"))
    #expect(world.changes.isEmpty)
    #expect(world.attached == ["archives"])

    let plan = try world.eject(dryRun: true).joined(separator: "\n")
    #expect(plan.contains("zsh (PID 20)"))
}

@Test func ejectIgnoresWhatDoesNotBlockItOrStopsAnyway() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen)
    let root = world.config.root
    seen.update {
        $0.processes = [(30, "/opt/homebrew/bin/macos-offload"), (31, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
                        (32, "/opt/watcher"), (33, root + "/bin/node"), (34, "/usr/libexec/diskarbitrationd")]
        $0.files = [(30, ["cwd 0x1 \(root)"]), (31, ["9 0x1 \(root)"]), (32, ["7 0x8001 \(root)/x"]),
                    (33, ["txt 0x1 \(root)/bin/node"]), (34, ["7 0x1 \(root)"]), (35, ["7 0x1 \(root)/gone"])]
    }
    let plan = try world.eject()
    #expect(plan.contains("Stopped node (PID 33)"))
    #expect(world.attached.isEmpty)
    #expect(world.changes.last == "/usr/sbin/diskutil eject /dev/disk987s1")
}

@Test(arguments: [124, 2])
func aFailedLookupOfOpenFilesNeverBlocksAnEject(_ code: Int32) throws {
    let seen = LockedBox(Seen(lsofExit: code))
    let world = try ejectWorld(seen)
    if code == 124 { seen.update { $0.files = [(111, ["7 0x1 \(world.config.root)/x"])] } }
    _ = try world.eject()
    #expect(world.attached.isEmpty)
}

@Test func ejectStopsToolsOfAMountedToolchainAndNamesTheOnesThatStay() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen, components: ["rustup"])
    let cargo = world.config.home + "/.rustup/toolchains/stable/bin/cargo"
    seen.update { $0.processes = [(111, "/bin/test"), (40, cargo)]; $0.files = [(40, ["txt 0x1 \(cargo)"])] }
    #expect(try world.eject(dryRun: true).contains("Stop cargo (PID 40)"))
    #expect(world.changes.isEmpty)
    #expect(try world.eject().contains("Stopped cargo (PID 40)"))

    seen.update { $0.processes = [(41, cargo)]; $0.ignoresTerm = true }
    let prep = EjectPreparation(runner: world.runner, timeout: 0.1)
    let error = #expect(throws: CommandError.self) { try prep.stopTools(in: world.config.home + "/.rustup") }
    #expect(error?.message.contains("cargo (PID 41)") == true)
}

@Test func theLastStepWaitsForABusyDiskAndNamesWhatKeepsIt() throws {
    let busy = ProcessResult(exitCode: 1, stdout: "", stderr: "Unmount of disk987 failed: at least one volume could not be unmounted")
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen)
    let other = ProcessResult(exitCode: 1, stdout: "", stderr: "Volume failed to eject")
    seen.update { $0.ejects = [busy, other] }
    world.ejectPatience = MountActions().ejectPatience
    _ = try world.eject()
    #expect(world.changes.filter { $0.hasSuffix("/dev/disk987s1") }.count == 3)
    #expect(world.snapshot()?.state == .waitingForVolume)
}

@Test func aRetryNeverEjectsAnotherDiskThatGotTheNumber() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen)
    let runner = EngineRunner { exe, args in
        if args == ["eject", "/dev/disk987s1"] {
            seen.update { $0.node = "/dev/disk555s1" }
            return ProcessResult(exitCode: 1, stdout: "", stderr: "Resource busy")
        }
        return try? world.runner.run(exe, arguments: args, environment: [:])
    }
    let actions = MountActions(runner: runner, state: world.state, probe: StaticMountProbe(dead: []))
    #expect(throws: CommandError.self) { try actions.eject(config: world.config, dryRun: false) }
    #expect(runner.commands.filter { $0 == "/usr/sbin/diskutil eject /dev/disk987s1" }.count == 1)
}

@Test func imagesOfOthersAndOtherVolumesAreNamedBeforeAnythingStops() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen)
    let node = world.config.root + "/bin/node"
    let other = try engineTemporaryDirectory()
    world.state.attachOther(world.config.root + "/Downloads/tool.dmg", at: "/Volumes/Tool")
    world.state.attachOther("/elsewhere/other.dmg", at: "/Volumes/Other")
    seen.update {
        $0.siblings = [other]
        $0.processes = [(33, node), (60, "/opt/editor")]
        $0.files = [(33, ["txt 0x1 \(node)"]), (60, ["7 0x1 \(other)/notes"])]
    }
    let error = try #require(#expect(throws: CommandError.self) { try world.eject() })
    #expect(error.exitCode == 75)
    #expect(error.message.contains("eject it: tool.dmg at /Volumes/Tool"))
    #expect(!error.message.contains("/Volumes/Other"))
    #expect(world.changes.isEmpty)
    #expect(world.runner.commands.contains { $0.contains("lsof") && $0.contains(other) })
    #expect(world.attached == ["archives"])
}

@Test func anEjectThatFailsMountsEverythingAgain() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen, components: ["archives", "previews", "derived-data"])
    let before = world.attached
    let attached = LockedBox(0)
    world.onAttach = { attached.update { $0 += 1 } }
    world.failEject = ["archives"]
    let busy = try #require(#expect(throws: CommandError.self) { try world.eject() })
    #expect(busy.exitCode == 75)
    #expect(busy.message.contains("archives is busy"))
    #expect(busy.message.contains("Everything is mounted again."))
    #expect(world.attached == before)
    #expect(attached.value == 2, "one busy image kept the others from being closed")
    #expect(world.snapshot()?.state == .ready)

    // The last step fails too.
    world.failEject = []
    seen.update { $0.ejects = [ProcessResult(exitCode: 1, stdout: "", stderr: "Resource busy")] }
    let last = try #require(#expect(throws: CommandError.self) { try world.eject() })
    #expect(last.exitCode == 75 && last.message.contains("Everything is mounted again."))
    #expect(world.attached == before)

    // What cannot come back is listed with the command for it.
    world.failAttach = ["previews"]
    seen.update { $0.ejects = [ProcessResult(exitCode: 1, stdout: "", stderr: "Resource busy")] }
    let partly = try #require(#expect(throws: CommandError.self) { try world.eject() })
    #expect(partly.exitCode == 75)
    #expect(partly.message.contains("Not mounted: previews"), "\(partly.message)")
    #expect(partly.message.contains(AgentLifecycle.repairCommand(world.config)))
}

@Test func anEjectHoldsTheLockUntilDiskutilReturns() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen)
    let wasFree = LockedBox<[Bool]>([])
    let config = world.config
    seen.update {
        $0.onEject = {
            let free = (try? MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 0) {}) != nil
            wasFree.update { $0.append(free) }
        }
    }
    _ = try world.eject()
    #expect(wasFree.value == [false])
}

/// Finder's eject stops nothing, so what `macos-offload eject` would stop is in the way of it.
@Test func theAgentNamesSimulatorsAndBuildsAndNeverStopsThem() throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen, components: ["devices", "derived-data"])
    let config = world.config
    let saved = try #require(world.saved())
    let mounts = try ManagedMounts.installed(config: config)
    let scope = EjectScope(volume: config.root, device: "/dev/disk987s1", mounts: mounts, installed: mounts, config: config, saved: saved)
    func inTheWay() throws -> String { try world.actions.blockers(scope, stopped: nil, prep: EjectPreparation(runner: world.runner)) }
    #expect(try inTheWay().isEmpty)

    seen.update { $0.processes = [(50, "launchd_sim"), (51, "/usr/bin/xcodebuild"), (52, "/Applications/Xcode.app/Contents/MacOS/Xcode"),
                                  (53, "/usr/libexec/mds"), (54, "/usr/bin/swift-build")]
                  $0.files = [(50, ["7 0x1 \(config.deviceMount)/A/data/x"]), (53, ["7 0x1 \(config.root)/x"])] }
    let text = try inTheWay()
    #expect(text.contains("shut down the simulators"))
    #expect(text.contains("wait for the build to finish: xcodebuild (PID 51)"))
    #expect(!text.contains("PID 52"), "an idle Xcode is not in the way")
    #expect(!text.contains("PID 54"), "a Swift package builds somewhere else")
    #expect(!text.contains("PID 53"), "nobody can quit a part of macOS")
    #expect(world.changes.isEmpty)

    seen.update { $0.lsofExit = 124 }
    let unknown = #expect(throws: CommandError.self) { try inTheWay() }
    #expect(unknown?.exitCode == 75)
}

/// The folder of the devices can be on the Mac while other parts for simulators are on the SSD.
@Test(arguments: ["test-devices", "xcode-apps", "runtimes", "devices"])
func onlyASimulatorThatUsesTheSSDIsInTheWay(_ id: String) throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen, components: ["archives", id])
    let config = world.config
    let saved = try #require(world.saved())
    let mounts = try ManagedMounts.installed(config: config)
    let folder = try #require(mounts.first { $0.id != "archives" }).mountPoint
    let scope = EjectScope(volume: config.root, device: "/dev/disk987s1", mounts: mounts, installed: mounts, config: config, saved: saved)
    func inTheWay() throws -> String {
        var prep = EjectPreparation(runner: world.runner)
        prep.parent = { [71: 70][$0] }
        return try world.actions.blockers(scope, stopped: nil, prep: prep)
    }
    let onTheMac = "launchd_sim \(config.home)/Elsewhere/Devices/A/data/var/run/launchd_bootstrap.plist"
    seen.update { $0.processes = [(70, "launchd_sim"), (71, "/bin/assetsd")]; $0.arguments = [70: onTheMac] }
    #expect(try inTheWay().isEmpty, "it uses nothing on the SSD")

    // One of its programs has a file there.
    seen.update { $0.files = [(71, ["9 0x1 \(folder)/x"])] }
    #expect(try inTheWay() == "  shut down the simulators")

    // It has just started, and has no file open yet.
    seen.update { $0.files = []; $0.arguments = [70: "launchd_sim \(folder)/A/data/var/run/launchd_bootstrap.plist"] }
    #expect(try inTheWay() == (id.hasSuffix("devices") ? "  shut down the simulators" : ""))

    // The app of an Xcode on the SSD, with its simulators on the Mac.
    let app = folder + "/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator"
    seen.update { $0.processes.append((72, app)); $0.arguments = [70: onTheMac]; $0.files = [(72, ["txt 0x1 \(app)"])] }
    #expect(try inTheWay() == "  quit it: Simulator (PID 72)")
}

/// Docker Desktop and OrbStack keep their disk where their own settings say, also when they are
/// no component of this install.
@Test(arguments: ["docker", "orbstack"], [true, false])
func aRunningVMWithItsDiskOnTheSSDStopsAnyEject(_ id: String, onDisk: Bool) throws {
    for components in [["archives"], ["archives", id]] {
        try checkRunningVM(id, onDisk: onDisk, components: components)
    }
}

/// The component alone says nothing: the product moves its disk only when its user tells it to.
@Test(arguments: ["docker", "orbstack"])
func aRunningVMThatWasNeverMovedDoesNotStopAnEject(_ id: String) throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen, components: ["archives", id])
    seen.update { $0.processes = [(50, id == "docker" ? "/Applications/Docker.app/Contents/MacOS/com.docker.backend" : "/Applications/OrbStack.app/Contents/MacOS/OrbStack Helper")] }
    _ = try world.eject()
}

private func checkRunningVM(_ id: String, onDisk: Bool, components: [String]) throws {
    let seen = LockedBox(Seen())
    let world = try ejectWorld(seen, components: components)
    let folder = onDisk ? world.config.root + "/VM" : world.config.home + "/VM"
    let (file, json) = id == "docker" ? ("Library/Group Containers/group.com.docker/settings-store.json", #"{"DataFolder":"\#(folder)"}"#)
        : (".orbstack/vmconfig.json", #"{"data_dir":"\#(folder)"}"#)
    let path = world.config.home + "/" + file
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try json.write(toFile: path, atomically: true, encoding: .utf8)
    let process = id == "docker" ? "/Applications/Docker.app/Contents/MacOS/com.docker.backend" : "/Applications/OrbStack.app/Contents/MacOS/OrbStack Helper"
    seen.update { $0.processes = [(50, process)] }
    if onDisk {
        let error = #expect(throws: CommandError.self) { try world.eject() }
        #expect(error?.exitCode == 75 && error?.message.contains("(PID 50)") == true)
        #expect(world.changes.isEmpty)
    } else { _ = try world.eject() }
}

/// The real lsof, with a child of this test that has its working folder there.
@Test func realOpenFilesAreFound() throws {
    let folder = try #require(realpath(try engineTemporaryDirectory(), nil).map { path -> String in
        defer { free(path) }
        return String(cString: path)
    })
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    child.currentDirectoryURL = URL(fileURLWithPath: folder)
    try child.run()
    defer { child.terminate(); child.waitUntilExit() }
    let prep = EjectPreparation(runner: SystemCommandRunner())
    let holders = prep.holders(on: [folder, folder + "/missing"], ignoring: [])
    #expect(holders.contains { $0.pid == child.processIdentifier && $0.name == "sleep" })
}

/// A whole eject of a disposable disk: a shell inside it stops it, and later it goes through.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aRealDiskWithAShellInItIsEjectedAfterTheShellLeaves() throws {
    let runner = SystemCommandRunner()
    let work = try engineTemporaryDirectory()
    let (disk, folder) = (work + "/disk.sparseimage", work + "/SSD")
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    func hdiutil(_ arguments: String...) throws {
        let result = try runner.run("/usr/bin/hdiutil", arguments: arguments, environment: [:])
        try #require(result.succeeded, "hdiutil \(arguments.joined(separator: " ")): \(result.stderr)")
    }
    try hdiutil("create", "-quiet", "-size", "10g", "-type", "SPARSE", "-fs", "APFS", "-volname", "OffloadEject", disk)
    try hdiutil("attach", "-nobrowse", "-owners", "on", "-mountpoint", folder, disk)
    let config = StorageConfig(root: folder + "/offload", home: try engineTemporaryDirectory())
    let actions = MountActions(reserve: SpaceReserve(freeBytes: { _ in 0 }))
    let mount = try #require(Components.mounts(ids: ["archives"], config: config).first)
    let shell = Process()
    defer {
        if shell.isRunning { shell.terminate(); shell.waitUntilExit() }
        _ = try? actions.unmount(managedMount: mount, dryRun: false)
        if (try? actions.state.mounts().entry(at: folder)) != nil { try? hdiutil("detach", folder) }
        try? FileManager.default.removeItem(atPath: disk)
    }
    try FileManager.default.createDirectory(atPath: config.root, withIntermediateDirectories: true)
    _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false,
                            components: ComponentRequest(only: ["archives"]))
    shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
    shell.arguments = ["-fc", "sleep 60; true"]
    shell.currentDirectoryURL = URL(fileURLWithPath: mount.mountPoint)
    try shell.run()

    let error = try #require(#expect(throws: CommandError.self) { try actions.eject(config: config, dryRun: false) })
    #expect(error.message.contains("cd out of it or close it: zsh (PID \(shell.processIdentifier))"), "\(error.message)")
    #expect(try actions.state.mounts().entry(at: mount.mountPoint) != nil)
    // The sleep is a child of the shell and stays in the folder too.
    _ = try runner.run("/usr/bin/pkill", arguments: ["-P", String(shell.processIdentifier)], environment: [:])
    shell.terminate()
    shell.waitUntilExit()

    _ = try actions.eject(config: config, dryRun: false)
    #expect(try actions.state.mounts().entry(at: folder) == nil)
    #expect(try actions.state.attachments().attachments(of: disk).isEmpty)
}

/// Seen on macOS 15: a program of a running simulator, whose path in `ps` does not show it. The
/// eject shuts that simulator down itself, and nobody can quit `assetsd` by hand.
@Test func programsOfARunningSimulatorDoNotStopAnEject() {
    struct Fixed: CommandRunning {
        func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
            let processes = ["\(getuid()) 50 launchd_sim /data/bootstrap.plist", "\(getuid()) 51 assetsd", "\(getuid()) 52 assetsd-helper", "\(getuid()) 53 /opt/editor"]
            let files = [51, 52, 53].map { "p\($0)\nf5\nG0x1;0x0\nn/disk/file" }
            return ProcessResult(exitCode: 0, stdout: (executable == "/bin/ps" ? processes : files).joined(separator: "\n"), stderr: "")
        }
    }
    var prep = EjectPreparation(runner: Fixed())
    prep.parent = { [51: 50, 52: 51, 53: 1][$0] }
    #expect(prep.holders(on: ["/disk"], ignoring: []).map(\.pid) == [53])
}

/// Seen on macOS 15 right after an app started in a simulator. Its helpers were ending, so macOS
/// knew neither their path nor their parent, and the eject told the user to quit them.
@Test(arguments: ["(BackgroundShortc)", "<defunct>", "<exiting>"])
func aProgramThatIsEndingDoesNotStopAnEject(_ name: String) {
    struct Fixed: CommandRunning {
        let name: String
        func run(_ executable: String, arguments: [String], environment: [String: String]) throws -> ProcessResult {
            let processes = ["\(getuid()) 51 \(name)", "\(getuid()) 52 /opt/editor (beta)", "\(getuid()) 53 (tool)/bin/editor"]
            let files = [51, 52, 53].map { "p\($0)\nf5\nG0x1;0x0\nn/disk/file" }
            return ProcessResult(exitCode: 0, stdout: (executable == "/bin/ps" ? processes : files).joined(separator: "\n"), stderr: "")
        }
    }
    var prep = EjectPreparation(runner: Fixed(name: name))
    prep.parent = { _ in nil }
    #expect(prep.holders(on: ["/disk"], ignoring: []).map(\.pid) == [52, 53])
}

@Test func theParentOfAProcessIsRead() {
    #expect(EjectPreparation.parent(of: getpid()) == getppid())
    #expect(EjectPreparation.parent(of: -1) == nil)
}

/// The call returns the error and leaves errno alone, so the log said "Undefined error: 0".
@Test func aFailedFlushNamesItsReason() {
    #expect(SystemVolumeSyncer.reason(EIO) == String(cString: strerror(EIO)))
    errno = EBUSY
    #expect(SystemVolumeSyncer.reason(-1) == String(cString: strerror(EBUSY)))
}

/// Every kind of device has a folder and an image of its own, and Xcode writes to all of them.
@Test(arguments: ["Xcode", "devicectl", "ios-deploy"])
func aProgramForDevicesUsesTheFilesOfEveryKindOfDevice(_ name: String) {
    let ids = Components.all.map(\.id).filter { $0.hasPrefix("device-support") }
    #expect(ids.count == 5)
    let used = EjectPreparation.components(usedBy: .init(uid: getuid(), pid: 50, path: "/somewhere/" + name))
    #expect(Set(ids).isSubset(of: used))
}

private struct BrokenSyncer: VolumeSyncing {
    let folder: String
    func sync(mountPoint: String) throws {
        if mountPoint == folder { throw CommandError("cannot flush \(folder): Input/output error", exitCode: 74) }
    }
}

@Test(arguments: [true, false]) func onlyAFolderOfAConnectionThatIsGoneIsForced(isDead: Bool) throws {
    let world = try ejectWorld(LockedBox(Seen()), components: ["archives", "previews"])
    let mounts = try ManagedMounts.installed(config: world.config)
    let folder = world.config.mountArchivesMount
    world.probe = StaticMountProbe(dead: isDead ? [folder] : [])
    let flusher = MountFlusher(state: world.state, syncer: BrokenSyncer(folder: folder), inProgress: FlushesInProgress())
    let steps = LockedBox<[String]>([])
    var actions = world.actions
    actions.onStep = { step in steps.update { $0.append(step) } }

    let left = actions.closeImages(mounts, config: world.config, flusher: flusher) { _, _ in true }

    #expect(left.map(\.id) == (isDead ? [] : ["archives"]))
    #expect(world.attached == left.map(\.id))
    #expect(world.runner.commands.filter { $0.contains("eject force") }.count == (isDead ? 1 : 0))
    #expect(steps.value.contains { $0.contains("The last changes in archives may be lost") } == isDead)
}
