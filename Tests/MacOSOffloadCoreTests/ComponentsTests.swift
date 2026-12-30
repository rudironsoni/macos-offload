import Foundation
import Testing
@testable import MacOSOffloadCore

private let standardStores = ["homebrew","cargo","uv","go","pip","swiftpm","bun","gradle","cocoapods"]
private let mountedTools = ["rustup", "jetbrains", "uv-python", "mise", "nvm", "android-sdk", "android-avd", "playwright",
                            "huggingface", "ollama", "pnpm", "colima"]
private let classic = ["devices", "derived-data", "archives"]
/// Without the device support of the other platforms, whose folders a test home does not have.
private let defaults = ["devices", "derived-data", "archives", "device-support", "previews", "test-devices"]

// MARK: - the catalogue

@Test func theCatalogueIsConsistent() {
    let config = StorageConfig(root: "/Volumes/Disk", home: "/Users/someone")
    let mounts = ManagedMounts.catalogue(config: config)

    #expect(Set(Components.all.map(\.id)).count == Components.all.count)
    #expect(Set(mounts.map(\.id)).count == mounts.count)
    #expect(Set(mounts.map(\.imagePath)).count == mounts.count)
    #expect(Set(mounts.map(\.volumeName)).count == mounts.count)
    #expect(Components.classicIDs == classic)
    #expect(ManagedMounts.classic(config: config).map(\.id) == classic)
    #expect(ManagedMounts.user(config: config).map(\.id).filter { !$0.hasPrefix("device-support-") } == defaults)

    for mount in mounts {
        // Only folders of the user, only images on the disk.
        #expect(mount.scope == .user, "\(mount.id)")
        let isTool = mountedTools.contains(mount.id)
        #expect(mount.mountPoint.hasPrefix(isTool ? "/Users/someone/" : "/Users/someone/Library/Developer/"), "\(mount.id)")
        #expect(mount.imagePath.hasPrefix(isTool ? "/Volumes/Disk/Tools/" : "/Volumes/Disk/Xcode/") && mount.imagePath.hasSuffix(mount.readOnlyRuntime ? ".dmg" : ".sparsebundle"), "\(mount.id)")
        // No mount inside another mount: the outer one would hide or trap the inner one.
        for other in mounts where other.id != mount.id {
            #expect(!PathMatching.isDescendant(mount.mountPoint, of: other.mountPoint), "\(mount.id) in \(other.id)")
        }
    }
    // What keeps the Mac working is never in the list.
    for forbidden in ["/Library/Developer/CommandLineTools", "/Library/Developer/CoreSimulator", "/Applications"] {
        #expect(!mounts.contains { $0.mountPoint.hasPrefix(forbidden) })
    }
    #expect(Components.all.filter { $0.tier == .yolo && !$0.mounts(config: config).isEmpty }.map(\.id) == ["xcode-apps", "runtimes", "runtime-image"] + mountedTools)
}

// MARK: - choosing

private let lab: [Component] = ["a", "b", "risky"].map { id in
    Component(id: id, title: id, tier: id == "risky" ? .yolo : .standard, whenUnplugged: "") { _ in [] }
}

@Test func profilesOnlyAndExceptChooseComponents() throws {
    #expect(try Components.select(.none, catalogue: lab) == ["a", "b"])
    #expect(try Components.select(ComponentRequest(profile: .standard), catalogue: lab) == ["a", "b"])
    #expect(try Components.select(ComponentRequest(profile: .yolo), catalogue: lab) == ["a", "b", "risky"])
    #expect(try Components.select(ComponentRequest(profile: .yolo, except: ["a"]), catalogue: lab) == ["b", "risky"])
    #expect(try Components.select(ComponentRequest(only: ["b", "a", "b"]), catalogue: lab) == ["a", "b"])
    #expect(try Components.select(ComponentRequest(only: ["a", "b"], except: ["a"]), catalogue: lab) == ["b"])
    #expect(try Components.select(ComponentRequest(profile: .yolo, only: ["risky"]), catalogue: lab) == ["risky"])
}

@Test func aRiskyComponentIsNeverChosenWithoutTheYoloProfile() {
    let error = #expect(throws: CommandError.self) {
        _ = try Components.select(ComponentRequest(only: ["a", "risky"]), catalogue: lab)
    }
    #expect(error?.exitCode == 64)
    #expect(error?.message.contains("--profile yolo") == true)
    #expect(error?.message.contains("risky") == true)
}

@Test func unknownNamesAndEmptyChoicesAreErrors() {
    let unknown = #expect(throws: CommandError.self) {
        _ = try Components.select(ComponentRequest(only: ["a", "nope"], except: ["neither"]), catalogue: lab)
    }
    #expect(unknown?.exitCode == 64)
    #expect(unknown?.message.contains("nope, neither") == true)
    #expect(unknown?.message.contains("a, b, risky") == true)

    let empty = #expect(throws: CommandError.self) {
        _ = try Components.select(ComponentRequest(except: ["a", "b"]), catalogue: lab)
    }
    #expect(empty?.exitCode == 64)
}

@Test func theCommandLineOptionsAreParsed() throws {
    #expect(try ComponentRequest.parse(profile: nil, only: nil, except: nil) == .none)
    #expect(try ComponentRequest.parse(profile: nil, only: nil, except: nil).isEmpty)
    let request = try ComponentRequest.parse(profile: "yolo", only: "a, b,,c", except: "d")
    #expect(request == ComponentRequest(profile: .yolo, only: ["a", "b", "c"], except: ["d"]))
    #expect(try ComponentRequest.parse(profile: "default", only: nil, except: nil).profile == .standard)
    let error = #expect(throws: CommandError.self) {
        _ = try ComponentRequest.parse(profile: "everything", only: nil, except: nil)
    }
    #expect(error?.exitCode == 64)
}

// MARK: - a first install

@Test func aFirstInstallMovesTheDefaultProfileAndSavesIt() throws {
    let world = try ComponentWorld()

    let actions = try world.install()

    #expect(world.attached == defaults)
    #expect(world.saved()?.components == defaults + ["runtime-installers"] + standardStores)
    #expect(world.saved()?.schemaVersion == 2)
    #expect(world.snapshot()?.mountedIDs == defaults)
    #expect(world.snapshot()?.state == .ready)
    #expect(actions.contains { $0.contains("iOS DeviceSupport") })
}

@Test func aFirstInstallOfOneComponentTouchesNothingElse() throws {
    let world = try ComponentWorld()

    _ = try world.install(ComponentRequest(only: ["derived-data"]))

    #expect(world.attached == ["derived-data"])
    #expect(world.saved()?.components == ["derived-data"])
    for mount in ManagedMounts.catalogue(config: world.config) where mount.id != "derived-data" {
        #expect(!FileManager.default.fileExists(atPath: mount.mountPoint), "\(mount.id) must not even be created")
    }
    // The agent later works on that list and no other.
    world.detachAll()
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    #expect(world.attached == ["derived-data"])
}

@Test func aDryRunInstallSavesNothingAndShowsOnlyWhatWasAskedFor() throws {
    let world = try ComponentWorld()

    let actions = try world.install(ComponentRequest(only: ["archives", "previews"]), dryRun: true)

    #expect(world.saved() == nil)
    #expect(world.attached.isEmpty)
    let attaches = actions.filter { $0.contains("image attach --mountPoint") }
    #expect(attaches.count == 2)
    #expect(attaches.contains { $0.contains("/Xcode/Archives") } && attaches.contains { $0.contains("UserData/Previews") })
}

@Test func aFailedFirstInstallIsForgottenAndTheSameCommandWorksAgain() throws {
    let world = try ComponentWorld()
    world.failAttach = ["archives"]

    #expect(throws: CommandError.self) {
        _ = try world.install(ComponentRequest(only: ["derived-data", "archives"]))
    }
    #expect(world.saved() == nil)

    world.failAttach = []
    _ = try world.install(ComponentRequest(only: ["derived-data", "archives"]))
    #expect(world.attached == ["derived-data", "archives"])
}

// MARK: - coming from 0.3.3

@Test func anInstallFrom033KeepsItsThreeMountsUntilMoreIsAskedFor() throws {
    let world = try ComponentWorld()
    try world.writeSaved(#"{"rootPath":"\#(world.config.root)","schemaVersion":1,"volumeUUID":"local:\#(world.config.root)"}"#)

    // The agent of the new version: the same three mounts, and the file is left as it was.
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    #expect(world.attached == classic)
    #expect(world.saved()?.schemaVersion == 1)
    #expect(world.saved()?.components == nil)
    #expect(world.status().components?.filter(\.installed).map(\.id) == classic)

    // Repair without options adds nothing, and now writes the list down.
    _ = try world.install()
    #expect(world.attached == classic)
    #expect(world.saved()?.components == classic)
    #expect(world.saved()?.schemaVersion == 2)
    #expect(world.saved()?.volumeUUID == "local:\(world.config.root)")

    // More is added only when it is asked for.
    _ = try world.install(ComponentRequest(profile: .standard))
    #expect(world.attached == defaults)
    #expect(world.saved()?.components == defaults + ["runtime-installers"] + standardStores)
}

@Test func installNeverRemovesAComponentItOnlySaysHowTo() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices", "archives"]))

    let actions = try world.install(ComponentRequest(only: ["previews"]))

    #expect(world.attached == ["devices", "archives", "previews"])
    #expect(world.saved()?.components == ["devices", "archives", "previews"])
    #expect(actions.contains { $0.contains("devices, archives stays installed") && $0.contains("mounts uninstall --only devices,archives") })
}

@Test func aFailedAdditionLeavesTheSavedListAsItWas() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data"]))
    world.failAttach = ["previews"]

    #expect(throws: CommandError.self) {
        _ = try world.install(ComponentRequest(only: ["previews"]))
    }

    #expect(world.saved()?.components == ["derived-data"], "the agent must not chase a mount that never worked")
}

@Test func aSavedListFromANewerVersionIsRefusedNotTrimmed() throws {
    let world = try ComponentWorld()
    try world.writeSaved(#"{"components":["derived-data","time-machine"],"rootPath":"\#(world.config.root)","schemaVersion":2,"volumeUUID":"local:\#(world.config.root)"}"#)

    let error = #expect(throws: CommandError.self) {
        _ = try world.actions.reconcile(config: world.config, dryRun: false)
    }
    #expect(error?.message.contains("time-machine") == true)
    #expect(error?.message.contains("newer") == true)
    #expect(world.attached.isEmpty)
    #expect(world.status().checks.contains { $0.status == .fail && $0.label == "Saved configuration is usable" })

    try world.writeSaved(#"{"rootPath":"\#(world.config.root)","schemaVersion":3,"volumeUUID":"x"}"#)
    let schema = #expect(throws: CommandError.self) {
        _ = try world.actions.reconcile(config: world.config, dryRun: false)
    }
    #expect(schema?.message.contains("schema version: 3") == true)
}

// MARK: - removing

@Test func oneComponentCanBeRemovedWhileTheRestStays() throws {
    let world = try ComponentWorld()
    let archives = world.config.mountArchivesMount
    try FileManager.default.createDirectory(atPath: archives, withIntermediateDirectories: true)
    _ = try world.install(ComponentRequest(only: ["devices", "derived-data", "archives"]))

    let actions = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)

    #expect(world.attached == ["devices", "derived-data"])
    #expect(world.saved()?.components == ["devices", "derived-data"])
    #expect(try enginePermissions(archives) == 0o755, "an ordinary folder again")
    #expect(actions.contains { $0.contains("eject") && $0.contains("Archives") })
    #expect(FileManager.default.fileExists(atPath: world.config.mountArchivesImage), "the data stays in its image")
    // The agent leaves the removed folder alone.
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    #expect(world.attached == ["devices", "derived-data"])
}

@Test func removingComponentsChecksWhatIsAskedFor() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices", "derived-data"]))
    func refused(_ request: ComponentRequest) -> CommandError? {
        #expect(throws: CommandError.self) {
            _ = try world.actions.uninstall(components: request, config: world.config, dryRun: false)
        }
    }

    #expect(refused(ComponentRequest(only: ["archives"]))?.message.contains("not installed: archives") == true)
    #expect(refused(ComponentRequest(only: ["devices", "derived-data"]))?.message.contains("every installed component") == true)
    #expect(refused(ComponentRequest(only: ["nope"]))?.message.contains("unknown component") == true)
    #expect(refused(ComponentRequest(profile: .yolo, only: ["devices"]))?.message.contains("--profile does not apply") == true)
    #expect(world.attached == ["devices", "derived-data"])
    #expect(world.saved()?.components == ["devices", "derived-data"])

    // --except: everything but the named ones.
    let dryRun = try world.actions.uninstall(components: ComponentRequest(except: ["devices"]), config: world.config, dryRun: true)
    #expect(dryRun.contains { $0.contains("DerivedData") })
    #expect(world.attached == ["devices", "derived-data"], "a dry run removes nothing")
    #expect(world.saved()?.components == ["devices", "derived-data"])
}

@Test func aComponentThatCannotBeUnmountedStaysOnTheList() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices", "derived-data", "archives"]))
    world.failEject = ["derived-data"]

    #expect(throws: CommandError.self) {
        _ = try world.actions.uninstall(components: ComponentRequest(only: ["derived-data", "archives"]), config: world.config, dryRun: false)
    }

    #expect(world.attached == ["devices", "derived-data"])
    #expect(world.saved()?.components == ["devices", "derived-data"])
}

@Test func aFullUninstallForgetsTheInstall() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data", "previews"]))

    let dryRun = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: true)
    #expect(dryRun.contains { $0.hasPrefix("rm -f") && $0.contains("mounts.json") })
    #expect(world.saved() != nil)

    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)

    #expect(world.attached.isEmpty)
    #expect(world.saved() == nil)
    #expect(world.snapshot() == nil)
    // So the next install is a first install again, with its own choice.
    _ = try world.install(ComponentRequest(only: ["archives"]))
    #expect(world.saved()?.components == ["archives"])
}

@Test func aFullUninstallThatCouldNotUnmountEverythingKeepsItsRecords() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data", "archives"]))
    world.failEject = ["archives"]

    #expect(throws: CommandError.self) {
        _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }

    #expect(world.saved()?.components == ["derived-data", "archives"])
}

// MARK: - status, flush, shims

@Test func statusChecksOnlyWhatIsInstalledAndListsTheRest() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["derived-data"]))

    let report = world.status()

    #expect(report.components?.map(\.id) == Components.all.map(\.id))
    #expect(report.components?.filter(\.installed).map(\.id) == ["derived-data"])
    #expect(!report.checks.contains { $0.label.contains("Mount devices") || $0.label.contains("Mount archives") })
    #expect(report.checks.contains { $0.label.hasPrefix("Mount derived-data is mounted at") && $0.status == .pass })

    let healthy = MountStatusReport(checks: [DoctorCheck(.pass, "Mount derived-data is mounted at /x")], components: report.components)
    let lines = MountStatusFormatter.messages(for: healthy)
    #expect(lines.first == "OK Xcode DerivedData is mounted")
    #expect(lines.contains("NOTE not installed: devices, archives, device-support, previews, test-devices, runtime-installers, homebrew, cargo, uv, go, pip, swiftpm, bun, gradle, cocoapods. To add: macos-offload mounts install --only devices,archives,device-support,previews,test-devices,runtime-installers,homebrew,cargo,uv,go,pip,swiftpm,bun,gradle,cocoapods"))
    // Nothing installed at all: no advice about adding.
    let none = MountStatusReport(checks: [], components: report.components?.map {
        ComponentStatus(id: $0.id, title: $0.title, tier: $0.tier, installed: false, whenUnplugged: "", mountPoints: [])
    })
    #expect(!MountStatusFormatter.messages(for: none).contains { $0.hasPrefix("NOTE") })
}

@Test func statusOfAMachineWithoutAnInstallCallsNothingInstalled() throws {
    let world = try ComponentWorld()
    #expect(world.status().components?.contains(where: \.installed) == false)
    #expect(try world.actions.componentStatuses(config: world.config).map(\.id) == Components.all.map(\.id))
}

@Test func flushAndDoctorLeaveOutWhatIsNotInstalled() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let syncer = RecordingSyncer()

    let outcomes = try MountFlusher(state: world.state, syncer: syncer).flush(config: world.config)

    let previews = "\(world.config.home)/Library/Developer/Xcode/UserData/Previews"
    #expect(outcomes.map(\.path) == [world.config.mountArchivesMount, previews, world.config.root])

    let doctor = Doctor(runner: world.runner).run(config: world.config, requireShims: false, validateSimctl: false)
    #expect(doctor.checks.contains { $0.status == .pass && $0.label == "CoreSimulator Devices is not managed by this install" })
}

@Test func theShimsOnlyGuardWhatIsInstalled() {
    let config = StorageConfig(root: "/Volumes/Disk", home: "/Users/someone")
    let onlyArchives = Components.mounts(ids: ["archives"], config: config)
    let onlyDevices = Components.mounts(ids: ["devices"], config: config)

    // DerivedData stayed on the Mac: a build does not need the disk, an archive still does.
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "build"], config: config, mounts: onlyArchives) == .prefersStorage)
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "archive"], config: config, mounts: onlyArchives) == .requiresStorage)
    #expect(ShimPolicy.xcodebuildBlocker(["-scheme", "App", "archive"], config: config, mounts: onlyArchives) == .archive)
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "archive", "-archivePath", "/tmp/A.xcarchive"], config: config, mounts: onlyArchives) == .prefersStorage)
    // The simulators stayed on the Mac: simctl is never held back, and neither is a simulator build.
    #expect(ShimPolicy.simctl(["list", "devices"], config: config, mounts: onlyArchives) == .passThrough)
    #expect(ShimPolicy.xcrun(["simctl", "boot", "X"], config: config, mounts: onlyArchives) == .passThrough)
    let simulatorBuild = ["build", "-scheme", "App", "-destination", "platform=iOS Simulator,name=iPhone 16"]
    #expect(ShimPolicy.xcodebuild(simulatorBuild, config: config, mounts: onlyArchives) == .prefersStorage)
    // Only the simulators moved: simctl needs the disk, a build for a Mac does not.
    #expect(ShimPolicy.simctl(["list", "devices"], config: config, mounts: onlyDevices) == .requiresStorage)
    #expect(ShimPolicy.xcodebuild(simulatorBuild, config: config, mounts: onlyDevices) == .requiresStorage)
    #expect(ShimPolicy.xcodebuild(["build", "-scheme", "App"], config: config, mounts: onlyDevices) == .prefersStorage)
}

@Test func theWrapperReadsTheInstalledListFromTheHome() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    world.detachAll()
    let gone = StorageConfig(root: world.config.root, home: world.config.home)
    try FileManager.default.removeItem(atPath: world.config.root)

    // Disk away, simulators not on it: simctl runs untouched, with no look at the disk.
    let plan = WrapperRunner(runner: world.runner).plan(.simctl, arguments: ["list", "devices"], config: gone)
    #expect(plan == .exec(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "devices"], environment: [:], warning: nil))
}

@Test func theGuardOfTheRealHomeTestLooksAtEveryFolderOfTheCatalogue() throws {
    let home = try engineTemporaryDirectory()
    let scratch = try engineTemporaryDirectory()
    let support = "\(home)/Library/Developer/Xcode/iOS DeviceSupport"
    try FileManager.default.createDirectory(atPath: "\(support)/17.0", withIntermediateDirectories: true)
    let options = MountVerificationOptions(
        mode: .e2e, scratchRoot: scratch, home: home, toolPath: "/usr/bin/false", runtime: nil, deviceType: nil,
        keepArtifacts: false, allowSystem: false, allowSimDelete: true, bootTimeoutSeconds: 1
    )

    let error = #expect(throws: CommandError.self) {
        try MountVerification(runner: EngineRunner { executable, _ in
            executable == "/bin/launchctl" ? ProcessResult(exitCode: 113, stdout: "", stderr: "") : nil
        }).run(options: options) { _ in }
    }

    #expect(error?.message.contains("iOS DeviceSupport contains data") == true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch).isEmpty)
}

// MARK: - a pretend machine

/// What the Info.plist of a sparsebundle says about its size. `volume` is what the volume inside really
/// has: the two differ when a resize was killed.
func writeCapacity(_ bytes: Int64, volume: Int64? = nil, of image: String) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: ["size": bytes, "volume": volume ?? bytes], format: .xml, options: 0)
    try data.write(to: URL(fileURLWithPath: image + "/Info.plist"))
}

/// A root, a home, and disk images that attach and eject in memory.
final class ComponentWorld: @unchecked Sendable {
    static let capacity: Int64 = 214_748_364_800
    let config: StorageConfig
    let state = LiveState()
    var failAttach: Set<String> {
        get { box.value.failAttach }
        set { box.update { $0.failAttach = newValue } }
    }
    var failEject: Set<String> {
        get { box.value.failEject }
        set { box.update { $0.failEject = newValue } }
    }
    private let box = LockedBox((failAttach: Set<String>(), failEject: Set<String>()))
    private(set) var runner: EngineRunner!
    var onAttach: () -> Void {
        get { attachHook.value }
        set { attachHook.update { $0 = newValue } }
    }
    private let attachHook = LockedBox<() -> Void>({})

    private let probe: MountProbing?

    init(probe: MountProbing? = nil, extra: @escaping EngineRunner.Handler = { _, _ in nil }) throws {
        self.probe = probe
        let root = try engineTemporaryDirectory()
        let home = try engineTemporaryDirectory()
        let config = StorageConfig(root: root, home: home)
        self.config = config
        let all = ManagedMounts.catalogue(config: config)
        for mount in all {
            try FileManager.default.createDirectory(atPath: mount.imagePath, withIntermediateDirectories: true)
        }
        let state = self.state
        let box = self.box
        let attachHook = self.attachHook
        runner = EngineRunner { executable, arguments in
            if let result = extra(executable, arguments) { return result }
            if arguments.starts(with: ["attach", "-nomount"]), let mount = all.first(where: { $0.imagePath == arguments.last }) {
                state.attach(mount)
                state.keepOnlyTheImage(mount)
                return nil
            }
            guard executable == "/usr/sbin/diskutil" else {
                return nil
            }
            if arguments.starts(with: ["image", "attach", "--mountPoint"]), let image = arguments.last,
               let mount = all.first(where: { $0.imagePath == image }) {
                if box.value.failAttach.contains(mount.id) {
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "attach failed for \(mount.id)")
                }
                state.attach(mount)
                attachHook.value()
                return nil
            }
            if arguments.starts(with: ["image", "resize", "--size"]), let image = arguments.last {
                guard (try? state.attachments().attachments(of: image).isEmpty) == true else {
                    return ProcessResult(exitCode: 35, stdout: "", stderr: "Resource temporarily unavailable")
                }
                // Seen with diskutil and hdiutil: the size that the image has already changes nothing inside.
                let bytes = Int64(arguments[3]) ?? 600_000_000
                if bytes < 1_000_000_000 || (try? DiskImageTool.capacity(of: image)) != bytes { try? writeCapacity(bytes, of: image) }
                return nil
            }
            if arguments.first == "eject", let target = arguments.last,
               let mount = all.first(where: { $0.mountPoint == target }) ?? state.mount(on: target) {
                if box.value.failEject.contains(mount.id) {
                    return ProcessResult(exitCode: 1, stdout: "", stderr: "\(mount.id) is busy")
                }
                state.detach(mount)
                return nil
            }
            if arguments.first == "info", let target = arguments.last, state.isMounted(at: target) {
                return diskInfo(["FilesystemType": "apfs"])
            }
            return nil
        }
    }

    /// A fake that refuses never changes its mind, so waiting for it only costs time.
    var ejectPatience: TimeInterval {
        get { patience.value }
        set { patience.update { $0 = newValue } }
    }
    private let patience = LockedBox<TimeInterval>(0)
    var diskSiblings: @Sendable (String, [MountEntry]) -> [MountEntry] = { _, _ in [] }
    /// So that no test depends on the Xcodes of this Mac.
    var xcodes: XcodePlaces? = try? placesWithAnXcode()

    var actions: MountActions {
        var actions = MountActions(runner: runner, state: state, reserve: SpaceReserve(freeBytes: { _ in 0 }), probe: probe ?? StaticMountProbe(dead: []))
        actions.ejectPatience = ejectPatience
        actions.systemPatience = 0
        actions.diskSiblings = diskSiblings
        if let xcodes { actions.xcodes = xcodes }
        // A signal that another test sends to this process must not stop a compact.
        actions.isStopped = { false }
        return actions
    }

    /// The ids of what is mounted, in catalogue order.
    var attached: [String] {
        ManagedMounts.catalogue(config: config).filter { state.isMounted(at: $0.mountPoint) }.map(\.id)
    }

    func install(_ request: ComponentRequest = .none, dryRun: Bool = false, localData: LocalDataPolicy = .requireChoice) throws -> [String] {
        try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: dryRun, components: request, localData: localData)
    }

    /// Images that say how large they are, which compact asks. The others are empty folders, because
    /// many tests look at what the disk has.
    func giveImagesASize() throws {
        for mount in ManagedMounts.catalogue(config: config) { try writeCapacity(Self.capacity, of: mount.imagePath) }
    }

    func detachAll() {
        ManagedMounts.catalogue(config: config).forEach(state.detach)
    }

    func saved() -> MountConfiguration? {
        try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: .default)
    }

    func snapshot() -> MountLifecycleSnapshot? {
        MountLifecycleFiles.loadSnapshot(config: config, fileManager: .default)
    }

    func status() -> MountStatusReport {
        actions.status(config: config, scope: .user)
    }

    func writeSaved(_ json: String) throws {
        try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
        try json.write(toFile: config.mountConfigurationPath, atomically: true, encoding: .utf8)
    }
}

final class LiveState: MountStateReading, @unchecked Sendable {
    private let lock = NSLock()
    /// A disk keeps its number while others come and go.
    private var mounted: [(mount: ManagedMount, number: Int)] = []
    private var withoutVolume: Set<String> = []
    private var others: [DiskImageAttachment] = []

    /// An image of another program.
    func attachOther(_ image: String, at mountPoint: String) {
        lock.withLock { others.append(DiskImageAttachment(imagePath: image, devices: ["/dev/disk90"], mountPoints: [mountPoint])) }
    }

    func keepOnlyTheImage(_ mount: ManagedMount) {
        lock.withLock { _ = withoutVolume.insert(mount.id) }
    }

    func attach(_ mount: ManagedMount) {
        lock.withLock {
            withoutVolume.remove(mount.id)
            let number = (20...).first { number in !mounted.contains { $0.number == number } } ?? 20
            mounted.append((mount, number))
        }
    }

    func detach(_ mount: ManagedMount) {
        lock.withLock { mounted.removeAll { $0.mount.id == mount.id } }
    }

    /// The one whose image has this whole disk.
    func mount(on device: String) -> ManagedMount? {
        lock.withLock { mounted.first { device == "/dev/disk\($0.number)" }?.mount }
    }

    func isMounted(at path: String) -> Bool {
        lock.withLock { mounted.contains { $0.mount.mountPoint == path } }
    }

    func mounts() throws -> [MountEntry] {
        lock.withLock {
            mounted.filter { !withoutVolume.contains($0.mount.id) }.map { mount, number in
                MountEntry(device: "/dev/disk\(number)s1", mountPoint: mount.mountPoint, fileSystem: "apfs", ownersIgnored: false)
            }
        }
    }

    func attachments() throws -> [DiskImageAttachment] {
        lock.withLock {
            mounted.map { mount, number in
                DiskImageAttachment(imagePath: mount.imagePath, devices: ["/dev/disk\(number)", "/dev/disk\(number)s1"], mountPoints: withoutVolume.contains(mount.id) ? [] : [mount.mountPoint])
            } + others
        }
    }
}

@Test func phaseFourRejectsEmptyFilters() {
    for value in ["", "  ", ", ,"] {
        #expect(throws: CommandError.self) { try ComponentRequest.parse(profile: nil, only: value, except: nil) }
        #expect(throws: CommandError.self) { try ComponentRequest.parse(profile: nil, only: nil, except: value) }
    }
}

@Test func phaseFourExceptAloneNeverExpandsAnExistingInstall() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try world.install(ComponentRequest(except: ["devices"]))
    #expect(world.attached == ["archives"])
    #expect(world.saved()?.components == ["archives"])
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(except: ["unknown"])) }
}

@Test func phaseFourInvalidRecordsStopAllChanges() throws {
    for fields in [#""schemaVersion":2"#, #""schemaVersion":2,"components":[]"#,
                   #""schemaVersion":2,"components":["archives","archives"]"#,
                   #""schemaVersion":2,"components":["unknown"]"#,
                   #""schemaVersion":1,"components":["archives"]"#, #""schemaVersion":3"#, "broken"] {
        let world = try ComponentWorld()
        _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
        let config = world.config
        let record = #"{"rootPath":"\#(config.root)","volumeUUID":"local:\#(config.root)",\#(fields)}"#
        try world.writeSaved(record)
        #expect(!world.status().passed)
        #expect(world.status().checks.contains { $0.label == "Saved configuration is usable" && $0.status == .fail })
        // Saving what is mounted is no change, and stopping it would only lose data.
        #expect(try MountFlusher(state: world.state, syncer: RecordingSyncer()).flush(config: config).count == 3)
        #expect(throws: (any Error).self) {
            try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: config, dryRun: false)
        }
        #expect(throws: (any Error).self) {
            try world.actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
        }
        #expect(world.attached == ["archives", "previews"])
        #expect(FileManager.default.fileExists(atPath: config.mountUserLaunchAgentPath))
        #expect((try? String(contentsOfFile: config.mountConfigurationPath, encoding: .utf8)) == record)
    }
}

@Test func phaseFourShimsCannotRecreateAnUninstalledSelection() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    _ = WrapperRunner(runner: world.runner).plan(.xcodebuild, arguments: ["build"], config: world.config)
    #expect(world.saved() == nil)
    #expect(world.snapshot() == nil)
    #expect(world.attached.isEmpty)
    _ = try world.install(ComponentRequest(only: ["previews"]))
    #expect(world.attached == ["previews"])
}

@Test func phaseFourExplicitDeviceSetsAndTestClonesRespectTheSelection() throws {
    let world = try ComponentWorld()
    let config = world.config
    let mounts = Components.mounts(ids: ["test-devices"], config: config)
    let path = try #require(mounts.first).mountPoint
    #expect(ShimPolicy.simctl(["--set", path, "list"], config: config, mounts: mounts) == .requiresStorage)
    #expect(ShimPolicy.simctl(["--set", config.root + "/custom", "list"], config: config, mounts: mounts) == .requiresStorage)
    #expect(ShimPolicy.xcrun(["simctl", "--set", path, "boot", "X"], config: config, mounts: mounts) == .requiresStorage)
    #expect(ShimPolicy.simctl(["list"], config: config, mounts: mounts) == .passThrough)
    let destination = ["-destination", "platform=iOS Simulator,name=iPhone 16"]
    for action in ["test", "test-without-building"] {
        #expect(ShimPolicy.xcodebuild(destination + [action], config: config, mounts: mounts) == .requiresStorage)
    }
    #expect(ShimPolicy.xcodebuild(destination + ["build"], config: config, mounts: mounts) == .prefersStorage)
}

@Test func phaseFourUninstallRefusesADifferentRootAndPreservesTheAgentOnFailure() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.detachAll()
    let other = world.config.replacingRoot(try engineTemporaryDirectory())
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: other, dryRun: false)
    }
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: other, scope: .user, unload: false, dryRun: false)
    }
    #expect(world.saved()?.components == ["archives", "previews"])
    #expect(FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
}

@Test func phaseFourPartialUninstallUpdatesTheSnapshot() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
    #expect(world.snapshot()?.mountedIDs == ["previews"])
}

@Test func phaseFourFailedAdditionsCannotLeaveUntrackedMountsOrLocks() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices"]))
    world.failAttach = ["previews"]
    #expect(throws: CommandError.self) {
        try world.install(ComponentRequest(only: ["archives", "previews"]))
    }
    #expect(world.saved()?.components == ["devices"])
    #expect(world.attached == ["devices"])
    for mount in Components.mounts(ids: ["archives", "previews"], config: world.config) {
        if FileManager.default.fileExists(atPath: mount.mountPoint) {
            #expect(try enginePermissions(mount.mountPoint) == 0o755)
        }
    }
}

@Test func phaseFourBusyRollbackKeepsTheImageTrackedAndReportsIt() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices"]))
    world.failAttach = ["previews"]
    world.failEject = ["archives"]
    let error = #expect(throws: CommandError.self) {
        try world.install(ComponentRequest(only: ["archives", "previews"]))
    }
    #expect(error?.message.contains("archives") == true)
    #expect(world.attached == ["devices", "archives"])
    #expect(world.saved()?.components == ["devices", "archives"])
}

@Test func phaseFourFailedUninstallPreservesTheAgent() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    world.failEject = ["archives"]
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    #expect(FileManager.default.fileExists(atPath: world.config.mountUserLaunchAgentPath))
}

@Test func phaseFourFailedAdditionRestoresOriginalFilesAndKeepsTheBackup() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices"]))
    let path = world.config.mountArchivesMount
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try "original".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    world.failAttach = ["previews"]
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives", "previews"]), localData: .backupOnly) }
    #expect((try? String(contentsOfFile: path + "/marker", encoding: .utf8)) == "original")
    let backup = world.config.mountUserBackupRoot
    let entries = try FileManager.default.subpathsOfDirectory(atPath: backup)
    #expect(entries.contains { $0.hasSuffix("/archives/marker") })
}

@Test func phaseFourWrongBackendAtAManagedPathIsNeverForceEjected() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let point = world.config.mountArchivesMount
    let foreign = world.config.root + "/lost/Foreign.sparsebundle"
    let state = FakeMountState(
        mounts: [MountEntry(device: "/dev/disk60s1", mountPoint: point, fileSystem: "apfs", ownersIgnored: false)],
        attachments: [DiskImageAttachment(imagePath: foreign, devices: ["/dev/disk60"], mountPoints: [point])]
    )
    let actions = MountActions(runner: world.runner, state: state, probe: StaticMountProbe(dead: [point]))
    _ = try actions.releaseOrphanedAttachments(config: world.config, dryRun: false)
    #expect(throws: CommandError.self) { try actions.reconcile(config: world.config, dryRun: false) }
    #expect(!world.runner.commands.contains { $0.contains("eject") })
}

@Test func phaseFourRefusesToForgetAStillLoadedAgent() throws {
    for unload in [true, false] {
        let world = try ComponentWorld()
        _ = try world.install(ComponentRequest(only: ["previews"]))
        let config = world.config
        world.detachAll()
        let runner = EngineRunner { executable, args in
            guard executable == "/bin/launchctl" else { return nil }
            if args.first == "print" {
                return ProcessResult(exitCode: 0, stdout: "\(config.mountUserLaunchAgentLabel) = { ... }", stderr: "")
            }
            return ProcessResult(exitCode: 5, stdout: "", stderr: "bootout failed")
        }
        let actions = MountActions(runner: runner, state: world.state)
        #expect(throws: CommandError.self) {
            try actions.uninstall(config: config, scope: .user, unload: unload, dryRun: false)
        }
        #expect(world.saved()?.components == ["previews"])
        #expect(FileManager.default.fileExists(atPath: config.mountUserLaunchAgentPath))
        if !unload { #expect(!runner.commands.contains { $0.contains("bootout") }) }
    }
}

@Test func phaseFourUninstallRefusesTheWrongVolumeAtTheRightPath() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["previews", "archives"]))
    let config = world.config
    world.detachAll()
    let runner = EngineRunner { executable, args in
        if executable == "/usr/sbin/diskutil", args.first == "info" {
            return diskInfo(["VolumeUUID": "OTHER-UUID"])
        }
        return nil
    }
    let actions = MountActions(runner: runner, state: world.state)
    #expect(throws: CommandError.self) {
        try actions.uninstall(components: ComponentRequest(only: ["archives"]), config: config, dryRun: false)
    }
    #expect(throws: CommandError.self) {
        try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    }
    #expect(world.saved()?.components == ["archives", "previews"])
}

@Test func phaseFourAnEjectThatLeavesAMountBehindCannotForgetIt() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices", "test-devices"]))
    let actions = MountActions(runner: EngineRunner(), state: world.state)
    #expect(throws: CommandError.self) {
        try actions.uninstall(components: ComponentRequest(only: ["test-devices"]), config: world.config, dryRun: false)
    }
    #expect(world.saved()?.components == ["devices", "test-devices"])
}

@Test func phaseFourPreservesUnmanagedDataPermissionsOnRemoval() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "test-devices"]))
    world.detachAll()
    let path = world.config.mountArchivesMount
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    try "local".write(toFile: path + "/local", atomically: true, encoding: .utf8)
    _ = try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
    #expect(try enginePermissions(path) == 0o700)
    #expect(try String(contentsOfFile: path + "/local", encoding: .utf8) == "local")
}

@Test func phaseFourRollbackRechecksThePreviousSelectionBeforeReportingReady() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices"]))
    world.failAttach = ["previews"]
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives", "previews"]), localData: .backupOnly) }
    #expect(world.snapshot()?.state == .ready)
    #expect(world.snapshot()?.mountedIDs == ["devices"])
    world.failAttach = ["devices"]
    world.detachAll()
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives"])) }
    #expect(world.snapshot()?.state == .failed)
}

@Test func phaseFourUninstallNeverRecursivelyDeletesAStateDirectory() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["previews"]))
    let path = world.config.mountStatePath
    try FileManager.default.moveItem(atPath: path, toPath: path + ".saved")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    try "keep".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    #expect(throws: (any Error).self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    #expect(FileManager.default.fileExists(atPath: path + "/marker"))
    #expect(world.saved()?.components == ["previews"])
}

@Test func phaseFourAQueuedAgentEventAfterUninstallIsHarmless() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    try world.actions.reconcileInstalled(config: world.config)
    #expect(world.saved() == nil)
    #expect(world.snapshot() == nil)
    #expect(world.attached.isEmpty)
}

@Test func phaseFiveUnfinishedWorkBlocksAgentAndConfigurationChanges() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.detachAll()
    let path = world.config.applicationSupportDirectory + "/mount-operation.json"
    try "truncated".write(toFile: path, atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) { try world.actions.reconcileInstalled(config: world.config) }
    #expect(throws: CommandError.self) { try world.install() }
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(components: ComponentRequest(only: ["archives"]), config: world.config, dryRun: false)
    }
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    #expect(world.attached.isEmpty)
    #expect(world.saved()?.components == ["archives", "previews"])
}

@Test func phaseFiveFirstInstallFailureNeverStrandsLocalData() throws {
    let world = try ComponentWorld()
    let path = world.config.mountArchivesMount
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try "original".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    world.failAttach = ["previews"]
    #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["archives", "previews"]), localData: .backupOnly) }
    #expect((try? String(contentsOfFile: path + "/marker", encoding: .utf8)) == "original")
    #expect(world.attached.isEmpty)
}

@Test func phaseFiveRestoreRequiresVerifiedMountsAndEnoughSpace() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let config = world.config
    let actions = try world.actions.restore(config: config, dryRun: true)
    #expect(actions.contains { $0.contains("Verify") })
    #expect(world.attached == ["archives"])
    #expect(throws: CommandError.self) {
        try world.actions.restore(config: config, dryRun: false, freeBytes: { _ in 0 })
    }
    #expect(world.attached == ["archives"])
    world.detachAll()
    #expect(throws: CommandError.self) { try world.actions.restore(config: config, dryRun: false) }
    #expect(world.saved()?.components == ["archives"])
}

@Test func phaseFiveUninstallCanBeReversedAfterAnInterruptedEject() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.failEject = ["previews"]
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    #expect(world.attached == ["previews"])
    #expect(try MountOperation.load(world.config).completed == ["archives"])
    world.failEject = []
    _ = try world.actions.recover(config: world.config, dryRun: true)
    #expect(world.attached == ["previews"])
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(world.attached == ["archives", "previews"])
    #expect(world.saved()?.components == ["archives", "previews"])
}

@Test func phaseFiveAgentRefusalDoesNotCreateAnUninstallJournal() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let runner = EngineRunner { executable, _ in
        executable == "/bin/launchctl" ? ProcessResult(exitCode: 0, stdout: "running", stderr: "") : nil
    }
    #expect(throws: CommandError.self) {
        try MountActions(runner: runner, state: world.state).uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    #expect(!FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
    #expect(world.attached == ["archives"])
}

@Test func phaseFiveRestoreRejectsAnOccupiedInternalTargetWithoutChangingIt() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let path = world.config.mountArchivesMount
    // The test mount table changes on eject. The underlying directory still holds a local file.
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    try "local".write(toFile: path + "/keep", atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) { try world.actions.restore(config: world.config, dryRun: false) }
    #expect(try String(contentsOfFile: path + "/keep", encoding: .utf8) == "local")
    #expect(world.saved()?.components == ["archives"])
    #expect(FileManager.default.fileExists(atPath: MountOperation.path(world.config)))
}

@Test func phaseFiveInternalDiskCannotBeEjectedOrHaveToolsStopped() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    #expect(throws: CommandError.self) { try world.actions.eject(config: world.config, dryRun: false) }
    #expect(!world.runner.commands.contains { $0.contains("/bin/kill") || $0.contains(" eject ") })
    #expect(world.attached == ["archives"])
}

@Test func phaseFivePreviewRejectsUnrelatedStorage() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    try world.writeSaved(#"{"rootPath":"\#(world.config.root)","volumeUUID":"OTHER","components":["archives"],"schemaVersion":2}"#)
    #expect(throws: CommandError.self) { try world.actions.restore(config: world.config, dryRun: true) }
    #expect(world.attached == ["archives"])
}

@Test func phaseFiveRecoveryNeverReplacesAnotherInstallation() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.failEject = ["previews"]
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    }
    try world.writeSaved(#"{"rootPath":"/unrelated","volumeUUID":"OTHER","components":["archives"],"schemaVersion":2}"#)
    #expect(throws: CommandError.self) { try world.actions.recover(config: world.config, dryRun: false) }
    #expect(world.saved()?.volumeUUID == "OTHER")
    #expect(world.attached == ["previews"])
}

@Test func phaseFiveBusyAdditionDoesNotStrandOtherOriginals() throws {
    let world = try ComponentWorld()
    let path = world.config.mountArchivesMount
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try "original".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    world.failAttach = ["test-devices"]
    world.failEject = ["previews"]
    #expect(throws: CommandError.self) {
        try world.install(ComponentRequest(only: ["archives", "previews", "test-devices"]), localData: .backupOnly)
    }
    #expect((try? String(contentsOfFile: path + "/marker", encoding: .utf8)) == "original")
    #expect(world.attached == ["previews"])
    world.failEject = []
    _ = try world.actions.recover(config: world.config, dryRun: false)
    #expect(world.attached.isEmpty)
    #expect(try String(contentsOfFile: path + "/marker", encoding: .utf8) == "original")
}

@Test func phaseFiveFailureInFinalSetupRestoresTheOriginalDirectory() throws {
    let world = try ComponentWorld()
    let path = world.config.mountArchivesMount
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try "original".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    #expect(throws: CommandError.self) {
        try world.actions.install(config: world.config, toolPath: "/tmp/macos-offload", scope: .user, load: false,
                                  dryRun: false, components: ComponentRequest(only: ["archives"]), localData: .backupOnly) {
            #expect(world.attached == ["archives"])
            throw CommandError("shim write failed")
        }
    }
    #expect(world.attached.isEmpty)
    #expect(world.saved() == nil)
    #expect(try String(contentsOfFile: path + "/marker", encoding: .utf8) == "original")
}

@Test func phaseSixStatusRejectsADeadAttachmentAfterQuickReplug() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let actions = MountActions(runner: world.runner, state: world.state,
                               probe: StaticMountProbe(dead: [world.config.mountArchivesMount]))
    let report = actions.status(config: world.config, scope: .user)
    #expect(!report.passed)
    #expect(report.lifecycle?.state == .failed)
    #expect(report.checks.contains { $0.status == .fail && $0.label.contains("stale") })
    #expect(world.attached == ["archives"])
    #expect(!world.runner.commands.contains { $0.contains("eject") })
    #expect(world.snapshot()?.state == .ready) // A status query does not publish an agent transition.
}

private extension ComponentWorld {
    func lifecycle(syncer: RecordingSyncer = RecordingSyncer()) -> AgentLifecycle {
        AgentLifecycle(config: config, actions: actions, flusher: MountFlusher(state: state, syncer: syncer))
    }

    func makeDeviceSet() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: config.deviceMount)
        try Data().write(to: URL(fileURLWithPath: config.deviceMount + "/device_set.plist"))
    }
}

@Test func phaseSixLocalConflictNotifiesOnceWithQuotedRepairAndPreservesData() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    world.detachAll()
    let path = world.config.mountArchivesMount
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    try "local".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    let agent = world.lifecycle()
    for _ in 0..<2 { #expect(throws: CommandError.self) { try agent.reconcile() } }
    let alerts = world.runner.commands.filter { $0.hasPrefix("/usr/bin/osascript ") }
    #expect(alerts.count == 1)
    #expect(alerts.first?.contains("macos-offload mounts repair --root \(world.config.root) --home \(world.config.home) --scope user --backup-only") == true)
    #expect(try String(contentsOfFile: path + "/marker", encoding: .utf8) == "local")
    #expect(!FileManager.default.fileExists(atPath: world.config.mountUserBackupRoot))
    #expect(world.attached.isEmpty)
    #expect(AgentLifecycle.repairCommand(StorageConfig(root: "/tmp/disk name", home: "/tmp/A'B"))
        == "macos-offload mounts repair --root '/tmp/disk name' --home '/tmp/A'\\''B' --scope user --backup-only")
}

@Test func phaseSixSleepFlushesAndNeverForcesBusyMountsThenWakeRestoresSelection() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let syncer = RecordingSyncer()
    let agent = world.lifecycle(syncer: syncer)
    world.failEject = ["archives"]
    try agent.sleep()
    #expect(syncer.synced.contains(world.config.mountArchivesMount))
    #expect(syncer.synced.contains(world.config.root))
    #expect(world.attached == ["archives"])
    #expect(world.snapshot()?.state != .ready)
    try agent.reconcile()
    #expect(world.attached == ["archives"])
    #expect(!world.runner.commands.contains { $0.contains("eject force") || $0.contains("/bin/kill") })
    try agent.wake()
    #expect(world.attached == ["archives", "previews"])
    #expect(world.snapshot()?.state == .ready)
}

@Test func phaseSixSleepRespectsJournalAndFailedFlush() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = world.lifecycle(syncer: RecordingSyncer(failing: [world.config.mountArchivesMount]))
    #expect(throws: CommandError.self) { try agent.sleep() }
    #expect(world.attached == ["archives"])
    try agent.wake()
    try Data().write(to: URL(fileURLWithPath: MountOperation.path(world.config)))
    #expect(throws: CommandError.self) { try agent.sleep() }
    #expect(world.attached == ["archives"])
}

@Test func phaseSixRuntimeReturnRetriesBusySetWithoutInterruptingOrLooping() throws {
    let runtime = LockedBox(true)
    let booted = LockedBox(false)
    let world = try ComponentWorld { exe, args in
        if args.first == "eject", let path = args.last {
            // The fake mount shares the bare directory. Move the fixture aside on detach.
            try? FileManager.default.moveItem(atPath: path + "/device_set.plist", toPath: path + ".fixture")
        }
        guard exe == "/usr/bin/xcrun" else { return nil }
        if args.contains("runtimes") {
            return ProcessResult(exitCode: 0, stdout: #"{"runtimes":[{"identifier":"ios1","isAvailable":\#(runtime.value)}]}"#, stderr: "")
        }
        let state = booted.value ? "Booted" : "Shutdown"
        return ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios1":[{"udid":"A","state":"\#(state)"}]}}"#, stderr: "")
    }
    _ = try world.install(ComponentRequest(only: ["devices", "archives"]))
    try world.makeDeviceSet()
    let agent = world.lifecycle()
    try agent.reconcile()
    runtime.update { $0 = false }
    try agent.reconcile()
    booted.update { $0 = true }
    runtime.update { $0 = true }
    try agent.reconcile()
    #expect(!world.runner.commands.contains { $0.contains("eject") || $0.contains("shutdown") })
    booted.update { $0 = false }
    try agent.reconcile()
    try agent.reconcile()
    #expect(world.runner.commands.filter { $0.contains("eject") } == ["/usr/sbin/diskutil eject \(world.config.deviceMount)"])
    #expect(Set(world.attached) == ["archives", "devices"])
    #expect(world.runner.commands.filter { $0.hasPrefix("/usr/bin/xcrun") }.allSatisfy {
        $0.contains("simctl --set \(world.config.deviceMount) ")
    })
}

/// macOS 26 keeps a simulator running after its disk was pulled. It then writes to a dead disk, and
/// the data that apps save after the return is lost.
@Test func aSimulatorThatOutlivedItsDiskIsShutDownWhenTheDiskReturns() throws {
    let booted = LockedBox(true)
    let world = try ComponentWorld { exe, args in
        guard exe == "/usr/bin/xcrun" else { return nil }
        if args.contains("shutdown") { booted.update { $0 = false } }
        if args.contains("runtimes") { return ProcessResult(exitCode: 0, stdout: #"{"runtimes":[]}"#, stderr: "") }
        let state = booted.value ? "Booted" : "Shutdown"
        return ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios1":[{"udid":"A","state":"\#(state)"}]}}"#, stderr: "")
    }
    _ = try world.install(ComponentRequest(only: ["devices"]))
    try world.makeDeviceSet()
    let agent = world.lifecycle()
    func shutdowns() -> [String] { world.runner.commands.filter { $0.contains(" shutdown ") } }

    try agent.reconcile()
    #expect(shutdowns().isEmpty, "a simulator on a healthy disk keeps running")

    // The fake mount shares the bare directory, which must be empty before a new attach.
    let plist = world.config.deviceMount + "/device_set.plist"
    world.detachAll()
    try FileManager.default.moveItem(atPath: plist, toPath: world.config.root + "/plist")
    world.onAttach = {
        // The bare folder is locked until something is mounted on it.
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: world.config.deviceMount)
        try? FileManager.default.moveItem(atPath: world.config.root + "/plist", toPath: plist)
    }
    try agent.reconcile()
    #expect(shutdowns() == ["/usr/bin/xcrun simctl --set \(world.config.deviceMount) shutdown A"])
    #expect(world.attached == ["devices"])
    try agent.reconcile()
    #expect(shutdowns().count == 1)
}

@Test func phaseSixPowerEventsAcknowledgeOnlySleepAndWaitUntilWakeCompletes() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let syncer = RecordingSyncer()
    let context = MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(),
                                    flusher: MountFlusher(state: world.state, syncer: syncer))
    let acknowledgements = LockedBox(0)
    context.powerEvent(0xe0000270) { acknowledgements.update { $0 += 1 } }
    #expect(acknowledgements.value == 1 && syncer.synced.isEmpty)
    context.powerEvent(0xe0000280) { acknowledgements.update { $0 += 1 } }
    #expect(phase61Wait { acknowledgements.value == 2 })
    #expect(!syncer.synced.isEmpty)
    #expect(world.attached.isEmpty)
    context.powerEvent(0xe0000320) { acknowledgements.update { $0 += 1 } }
    #expect(world.attached.isEmpty)
    context.powerEvent(0xe0000300) { acknowledgements.update { $0 += 1 } }
    let deadline = Date().addingTimeInterval(2)
    while world.attached.isEmpty && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    #expect(world.attached == ["archives"])
    #expect(acknowledgements.value == 2)
}

@Test func phaseSixDetectsLocalFilesWrittenAfterDisconnectionWithoutDiskEvents() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = world.lifecycle()
    world.detachAll()
    let path = world.config.mountArchivesMount
    let disk = world.config.root + ".offline"
    try FileManager.default.moveItem(atPath: world.config.root, toPath: disk)
    defer { try? FileManager.default.moveItem(atPath: disk, toPath: world.config.root) }
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(!world.runner.commands.contains { $0.contains("osascript") })
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    try "local".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    try agent.poll()
    try agent.poll()
    #expect(world.runner.commands.filter { $0.contains("osascript") }.count == 1)
    #expect(try String(contentsOfFile: path + "/marker", encoding: .utf8) == "local")
    #expect(!FileManager.default.fileExists(atPath: world.config.root))
}

@Test func phaseSixPollingDoesNotReconcileHealthyMountsOrQueryUnselectedDeviceSets() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = world.lifecycle()
    try agent.reconcile()
    let before = world.snapshot()
    try agent.poll()
    #expect(world.snapshot() == before)
    #expect(!world.runner.commands.contains { $0.contains("simctl") })
}

@Test func phaseSixSleepLeavesBootedSimulatorsRunning() throws {
    let world = try ComponentWorld { exe, _ in
        if exe == "/usr/bin/xcrun" {
            return ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios":[{"udid":"A","state":"Booted"}]}}"#, stderr: "")
        }
        return nil
    }
    _ = try world.install(ComponentRequest(only: ["devices", "archives"]))
    try world.makeDeviceSet()
    let agent = world.lifecycle()
    try agent.sleep()
    #expect(world.attached == ["devices"])
    #expect(!world.runner.commands.contains { $0.contains("shutdown") || $0.contains("force") })
    try agent.wake()
    #expect(world.attached == ["devices", "archives"])
}

@Test func phaseSixExpiredSleepRequestDoesNotStartLaterIO() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let syncer = RecordingSyncer()
    let agent = world.lifecycle(syncer: syncer)
    try agent.sleep(deadline: .now)
    #expect(syncer.synced.isEmpty)
    #expect(world.attached == ["archives"])
    #expect(world.snapshot()?.state == .ready)
}

@Test func phaseSixRuntimeMustStillBeAvailableWhenTheSetBecomesIdle() throws {
    let runtime = LockedBox(true)
    let booted = LockedBox(true)
    let world = try ComponentWorld { exe, args in
        guard exe == "/usr/bin/xcrun" else { return nil }
        if args.contains("runtimes") {
            return ProcessResult(exitCode: 0, stdout: #"{"runtimes":[{"identifier":"ios1","isAvailable":\#(runtime.value)}]}"#, stderr: "")
        }
        let state = booted.value ? "Booted" : "Shutdown"
        return ProcessResult(exitCode: 0, stdout: #"{"devices":{"ios1":[{"udid":"A","state":"\#(state)"}]}}"#, stderr: "")
    }
    _ = try world.install(ComponentRequest(only: ["devices"]))
    try world.makeDeviceSet()
    let agent = world.lifecycle()
    try agent.reconcile()
    for available in [false, true, false] {
        runtime.update { $0 = available }
        try agent.poll()
    }
    booted.update { $0 = false }
    try agent.poll()
    #expect(!world.runner.commands.contains { $0.contains("eject") })
}

@Test func phaseSixStatusDoesNotChangeTheManagedDirectoryModificationTime() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let path = world.config.mountArchivesMount
    let time = Date(timeIntervalSince1970: 1_600_000_000)
    try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: path)
    let actions = MountActions(runner: world.runner, state: world.state, probe: SystemMountProbe())
    #expect(actions.status(config: world.config, scope: .user).passed)
    #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == time)
}

@Test func phaseSixMissingMountCannotReportCachedReadyAfterDisappearance() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    world.detachAll()
    let report = world.status()
    #expect(!report.passed)
    #expect(report.lifecycle?.state == .failed)
    #expect(report.lifecycle?.mountedIDs.isEmpty == true)
}

@Test func phase61SleepFlushesBackingStoreAfterDetachAndReportsBusyImage() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.failEject = ["previews"]
    let syncer = RecordingSyncer()
    let agent = world.lifecycle(syncer: syncer)
    try agent.sleep()
    #expect(syncer.synced.filter { $0 == world.config.root }.count == 2)
    #expect(world.snapshot()?.lastError?.contains("previews") == true)
    #expect(world.attached == ["previews"])
    try agent.wake()
    #expect(world.snapshot()?.state == .ready)
    #expect(MountStatusFormatter.messages(for: world.status()).joined().contains("Last sleep"))
}

@Test func sleepTriesAnImageAgainAndStillReleasesTheOthers() throws {
    let refusals = LockedBox(1)
    let world = try ComponentWorld { exe, args in
        guard exe == "/usr/sbin/diskutil", args.first == "eject", refusals.value > 0 else { return nil }
        refusals.update { $0 -= 1 }
        return ProcessResult(exitCode: 1, stdout: "", stderr: "Volume failed to eject")
    }
    world.ejectPatience = MountActions().ejectPatience
    _ = try world.install(ComponentRequest(only: ["archives", "previews", "derived-data"]))
    try world.lifecycle().sleep()
    #expect(refusals.value == 0)
    #expect(world.attached.isEmpty)
    #expect(world.snapshot()?.lastError == nil)

    try world.lifecycle().wake()
    world.failEject = ["archives", "previews"]
    let syncer = RecordingSyncer()
    try world.lifecycle(syncer: syncer).sleep(deadline: .now + .seconds(4))
    #expect(Set(world.attached) == ["archives", "previews"])
    #expect(syncer.synced.last == world.config.root)
}

@Test func phase61BuildInProgressProtectsBuildOutputsDuringAutomaticSleep() throws {
    let world = try ComponentWorld { exe, _ in
        exe == "/bin/ps" ? ProcessResult(exitCode: 0, stdout: "\(getuid()) 222 /usr/bin/xcodebuild\n", stderr: "") : nil
    }
    _ = try world.install(ComponentRequest(only: ["archives", "derived-data", "device-support"]))
    try world.lifecycle().sleep()
    #expect(Set(world.attached) == ["archives", "derived-data"])
    #expect(world.snapshot()?.lastError?.contains("xcodebuild") == true)
    #expect(!world.runner.commands.contains { $0.contains("/bin/kill") })
}

@Test func phase61AgentRestartRechecksActualMountsAfterPartialSleep() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    world.failEject = ["archives"]
    try world.lifecycle().sleep()
    try world.lifecycle().reconcile()
    #expect(world.snapshot()?.state == .ready)
    #expect(world.attached == ["archives", "previews"])
    #expect(MountStatusFormatter.messages(for: world.status()).joined().contains("Last wake"))
}

private func phase61Context(_ world: ComponentWorld, timeout: TimeInterval = 1,
                            syncer: any VolumeSyncing = RecordingSyncer()) -> MountAgentContext {
    MountAgentContext(actions: world.actions, config: world.config, effectiveRoot: EffectiveRootCache(),
                      flusher: MountFlusher(state: world.state, syncer: syncer), sleepLimit: timeout, settleDelay: 0.1)
}

private func phase61Wait(_ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(4)
    while !condition() && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    return condition()
}

@Test func phase61TimeoutAcknowledgesOnceAndLateFlushCannotDetachOnWake() throws {
    struct Blocked: VolumeSyncing {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        func sync(mountPoint: String) throws {
            started.signal()
            _ = resume.wait(timeout: .now() + 2)
        }
    }
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let blocked = Blocked()
    let context = phase61Context(world, timeout: 0.3, syncer: blocked)
    let count = LockedBox(0)
    context.powerEvent(0xe0000280, token: 42) { count.update { $0 += 1 } }
    #expect(blocked.started.wait(timeout: .now() + 1) == .success)
    #expect(count.value == 0)
    context.powerEvent(0xe0000280, token: 42) { count.update { $0 += 1 } }
    #expect(phase61Wait { count.value == 1 })
    context.powerEvent(0xe0000300) {}
    blocked.resume.signal()
    #expect(phase61Wait { world.snapshot()?.state == .ready })
    #expect(count.value == 1)
    #expect(!world.runner.commands.contains { $0.contains("eject") })
}

@Test func phase61MaintenanceAndRapidResleepCancelRemountUntilFullWake() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let context = phase61Context(world)
    let count = LockedBox(0)
    context.powerEvent(0xe0000280, token: 7) { count.update { $0 += 1 } }
    #expect(phase61Wait { count.value == 1 })
    context.powerEvent(0xe0000320) {}
    context.trigger()
    Thread.sleep(forTimeInterval: 0.2)
    #expect(world.attached.isEmpty)
    context.powerEvent(0xe0000300) {}
    context.powerEvent(0xe0000280, token: 8) { count.update { $0 += 1 } }
    #expect(phase61Wait { count.value == 2 })
    Thread.sleep(forTimeInterval: 0.2)
    #expect(world.attached.isEmpty)
    context.powerEvent(0xe0000300) {}
    #expect(phase61Wait { world.attached == ["archives"] })
}

@Test func phase61LateDriveRecoversWithoutAnotherDiskEvent() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let context = phase61Context(world)
    let done = DispatchSemaphore(value: 0)
    context.powerEvent(0xe0000280) { done.signal() }
    #expect(done.wait(timeout: .now() + 2) == .success)
    let offline = world.config.root + ".offline"
    try FileManager.default.moveItem(atPath: world.config.root, toPath: offline)
    context.powerEvent(0xe0000300) {}
    #expect(phase61Wait { world.snapshot()?.state == .waitingForVolume })
    try FileManager.default.moveItem(atPath: offline, toPath: world.config.root)
    #expect(phase61Wait { world.snapshot()?.state == .ready })
    #expect(world.attached == ["archives"])
}

@Test func phase61SleepReportsAttachmentsOutsideTheMountTable() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives", "previews"]))
    let archive = try #require(Components.mounts(ids: ["archives"], config: world.config).first)
    struct Lingering: MountStateReading {
        let state: LiveState
        let image: String
        func mounts() throws -> [MountEntry] { try state.mounts() }
        func attachments() throws -> [DiskImageAttachment] {
            var results = try state.attachments()
            if results.attachments(of: image).isEmpty {
                results.append(DiskImageAttachment(imagePath: image, devices: ["/dev/disk822"], mountPoints: []))
            }
            return results
        }
    }
    let state = Lingering(state: world.state, image: archive.imagePath)
    let agent = AgentLifecycle(config: world.config, actions: MountActions(runner: world.runner, state: state),
                               flusher: MountFlusher(state: state, syncer: RecordingSyncer()))
    try agent.sleep()
    #expect(world.attached.isEmpty)
    #expect(world.snapshot()?.lastError?.contains("still attached") == true)
    try agent.sleep()
    #expect(world.snapshot()?.lastError?.contains("still attached") == true)
}

@Test func phase61ActiveDeviceAndPreviewSessionsArePreserved() throws {
    let world = try ComponentWorld { exe, _ in
        guard exe == "/bin/ps" else { return nil }
        return ProcessResult(exitCode: 0, stdout: "\(getuid()) 31 /usr/bin/devicectl\n\(getuid()) 32 /bin/XCPreviewAgent", stderr: "")
    }
    _ = try world.install(ComponentRequest(only: ["previews", "device-support", "archives"]))
    try world.lifecycle().sleep()
    #expect(Set(world.attached) == ["previews", "device-support"])
}

@Test func phase61WrongDiskOnWakeIsReportedOnceAndDoesNotTriggerAttach() throws {
    let wrong = LockedBox(false)
    let world = try ComponentWorld { exe, args in
        guard wrong.value, exe == "/usr/sbin/diskutil", args.first == "info" else { return nil }
        return diskInfo(["VolumeUUID": "99B67790-5353-455E-9B72-2F6A2B0DC4C8"])
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = world.lifecycle()
    try agent.sleep()
    wrong.update { $0 = true }
    #expect(throws: CommandError.self) { try agent.wake() }
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(world.snapshot()?.state == .blockedWrongVolume)
    #expect(world.attached.isEmpty)
    #expect(world.runner.commands.filter { $0.hasPrefix("/usr/bin/osascript") }.count == 1)
    wrong.update { $0 = false }
    try agent.reconcile()
    #expect(world.snapshot()?.lastSleep?.wake?.contains("reattached") == true)
}

@Test func phase61CancelledWindowInterruptsAnInFlightCommand() throws {
    // Cancel only once the child is running, independently of queue load.
    let marker = try engineTemporaryDirectory() + "/child-started"
    let window = PowerWindow(deadline: nil, valid: { !FileManager.default.fileExists(atPath: marker) })
    let result = try PowerWindow.$current.withValue(window) {
        try SystemCommandRunner().run("/bin/sh", arguments: ["-c", #": > "$1"; exec /bin/sleep 5"#, "test", marker])
    }
    #expect(FileManager.default.fileExists(atPath: marker))
    #expect(result.exitCode == 124)
}

@Test func phase61WakeCannotPublishReadyForAnUnresponsiveNewMount() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    try world.lifecycle().sleep()
    let actions = MountActions(runner: world.runner, state: world.state,
                               probe: StaticMountProbe(dead: [world.config.mountArchivesMount]))
    let agent = AgentLifecycle(config: world.config, actions: actions,
                               flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()))
    #expect(throws: CommandError.self) { try agent.wake() }
    #expect(world.snapshot()?.state != .ready)
}

@Test func phase61WakeDuringFlushAcknowledgesAndWaitsForOutstandingIO() throws {
    struct Paused: VolumeSyncing {
        let start = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        func sync(mountPoint: String) throws {
            start.signal()
            _ = release.wait(timeout: .now() + 2)
        }
    }
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let pause = Paused()
    let context = phase61Context(world, timeout: 2, syncer: pause)
    let count = LockedBox(0)
    context.powerEvent(0xe0000280) { count.update { $0 += 1 } }
    #expect(pause.start.wait(timeout: .now() + 1) == .success)
    context.powerEvent(0xe0000300) {}
    #expect(count.value == 1)
    pause.release.signal()
    #expect(phase61Wait { world.snapshot()?.state == .ready })
    #expect(world.snapshot()?.lastSleep?.summary.contains("incomplete") == true)
    #expect(count.value == 1)
    #expect(!world.runner.commands.contains { $0.contains("eject") })
}

@Test func phase61LockedVolumeWaitsForUnlockWithoutTouchingLocalFolders() throws {
    let locked = LockedBox(false)
    let id = "32A3BB57-4D47-4183-9C57-BA6A03348F08"
    let world = try ComponentWorld { exe, args in
        guard exe == "/usr/sbin/diskutil", args.first == "info" else { return nil }
        if args.last == id && locked.value {
            return diskInfo(["VolumeUUID": id, "Locked": true])
        }
        return diskInfo(["VolumeUUID": id])
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let agent = world.lifecycle()
    try agent.sleep()
    let path = world.config.mountArchivesMount
    // Model an SSD mounted at the fixture root. A temporary folder on the
    // startup volume otherwise lacks a /Volumes-relative path.
    let saved = try #require(world.saved())
    try MountLifecycleFiles.write(configuration: saved.with(volumeRelativePath: ""),
                                  config: world.config, fileManager: .default)
    let offline = world.config.root + ".locked"
    locked.update { $0 = true }
    try FileManager.default.moveItem(atPath: world.config.root, toPath: offline)
    #expect(throws: CommandError.self) { try agent.wake() }
    #expect(world.snapshot()?.state == .waitingForVolume)
    #expect(world.snapshot()?.lastSleep?.wake == "waitingForVolume")
    #expect(world.attached.isEmpty)
    #expect(try enginePermissions(path) == 0o555)
    #expect(!world.runner.commands.contains { $0.lowercased().contains("unlockvolume") })
    #expect(world.runner.commands.contains { $0.hasSuffix("info -plist \(id)") })
    locked.update { $0 = false }
    try FileManager.default.moveItem(atPath: offline, toPath: world.config.root)
    try agent.reconcile()
    #expect(world.snapshot()?.state == .ready)
}

@Test func phase61PeriodicFlushYieldsToSleepBeforeAnotherSyncOrDetach() throws {
    struct Paused: VolumeSyncing {
        let start = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let calls = LockedBox([String]())
        func sync(mountPoint: String) throws {
            calls.update { $0.append(mountPoint) }
            start.signal()
            _ = release.wait(timeout: .now() + 2)
        }
    }
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["archives"]))
    let pause = Paused()
    let cache = EffectiveRootCache()
    let context = phase61Context(world, timeout: 2)
    let agent = MountAgent(actions: world.actions, flusher: MountFlusher(state: world.state, syncer: pause),
                           flushInterval: 0.02)
    let timer = try #require(agent.startFlushTimer(config: world.config, effectiveRoot: cache, context: context))
    defer { timer.cancel() }
    #expect(pause.start.wait(timeout: .now() + 2) == .success)
    let done = DispatchSemaphore(value: 0)
    context.powerEvent(0xe0000280) { done.signal() }
    #expect(done.wait(timeout: .now() + 0.1) == .timedOut)
    #expect(world.attached == ["archives"])
    pause.release.signal()
    #expect(done.wait(timeout: .now() + 2) == .success)
    #expect(pause.calls.value == [world.config.mountArchivesMount])
    #expect(world.attached.isEmpty)
}

@Test func phaseSevenRepeatedYoloAddsMissingStoresAndPreservesBusyDependencies() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices"]))
    _ = try world.install()
    #expect(world.attached == ["devices"])
    _ = try world.install(ComponentRequest(profile: .yolo))
    #expect(world.attached == ["xcode-apps","runtimes"] + defaults + mountedTools)
    let before = world.runner.commands.filter { $0.contains("image attach") }.count
    _ = try world.install(ComponentRequest(profile: .yolo))
    #expect(world.runner.commands.filter { $0.contains("image attach") }.count == before)
    world.failEject = ["devices"]
    let agent = world.lifecycle()
    try agent.sleep()
    #expect(world.attached.contains("runtimes"))
    #expect(world.attached.contains("xcode-apps"))
    try agent.wake()
    world.failEject = []
    try agent.sleep()
    let last = world.runner.commands.filter { $0.contains("diskutil eject") }.suffix(2)
    #expect(last.first?.contains("Profiles/Runtimes") == true)
    #expect(last.last?.contains("Offload/Xcodes") == true)
}

@Test func phaseSevenLoginEnvironmentRestoredAtUninstallAndOnAgentRestart() throws {
    let env = LockedBox("/Prior")
    let world = try ComponentWorld { exe, args in
        if exe == "/bin/launchctl", args.first == "getenv" {
            return ProcessResult(exitCode: 0, stdout: env.value, stderr: "")
        }
        if exe == "/bin/launchctl", args.first == "setenv" { env.update { $0 = args.last! } }
        return nil
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    _ = try XcodesSettings(config: world.config, runner: world.runner).configure(shell: true, app: false, dryRun: false)
    env.update { $0 = "" }
    try world.lifecycle().reconcile()
    #expect(env.value == world.config.xcodeRoot)
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    #expect(env.value == "/Prior")
    #expect(!FileManager.default.fileExists(atPath: world.config.home + "/.zshrc"))
}

@Test func phaseSevenRuntimeRemovalWaitsForActiveDeviceSet() throws {
    let world = try ComponentWorld { exe, args in
        if exe == "/usr/bin/xcrun", args.contains("devices") {
            return ProcessResult(exitCode: 0, stdout: #"{"devices":{"iOS":[{"udid":"A","state":"Booted"}]}}"#, stderr: "")
        }
        return nil
    }
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["runtimes","devices"]))
    try world.makeDeviceSet()
    #expect(throws: CommandError.self) {
        try world.actions.uninstall(components: ComponentRequest(only: ["runtimes"]), config: world.config, dryRun: false)
    }
    #expect(world.attached == ["runtimes","devices"])
    #expect(!world.runner.commands.contains { $0.contains("shutdown") || $0.contains("eject") })
}

@Test func phaseSevenYoloWithExistingRuntimeRequiresConsentBeforeAddingAnything() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["devices"]))
    let path = world.config.userProfiles + "/Runtimes"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try "existing".write(toFile: path + "/marker", atomically: true, encoding: .utf8)
    let error = #expect(throws: CommandError.self) { try world.install(ComponentRequest(profile: .yolo)) }
    #expect(error?.message.contains("--migrate") == true)
    #expect(world.saved()?.components == ["devices"])
    #expect(world.attached == ["devices"])
    #expect(try String(contentsOfFile: path + "/marker", encoding: .utf8) == "existing")
}

@Test func phaseSevenOfflineSelectionNotificationShowsRecoveryWithoutRunningIt() throws {
    let selected = LockedBox("")
    let world = try ComponentWorld { exe, _ in
        if exe == "/usr/bin/xcode-select" { return ProcessResult(exitCode: 0, stdout: selected.value, stderr: "") }
        return nil
    }
    _ = try world.install(ComponentRequest(only: ["archives"]))
    selected.update { $0 = world.config.xcodeRoot + "/Xcode.app/Contents/Developer" }
    world.detachAll()
    try FileManager.default.moveItem(atPath: world.config.root, toPath: world.config.root + ".offline")
    let agent = world.lifecycle()
    for _ in 0..<2 { #expect(throws: CommandError.self) { try agent.reconcile() } }
    #expect(world.runner.commands.filter { $0.hasPrefix("/usr/bin/osascript") && $0.contains(XcodesCompatibilityActions.recovery) }.count == 1)
    #expect(!world.runner.commands.contains { $0.hasPrefix("sudo") || $0.hasPrefix("/usr/bin/sudo") })
}

@Test func phaseSevenDoctorDistinguishesAnInstalledAgentFromALoadedAgent() throws {
    let variable = LockedBox("")
    let world = try ComponentWorld { exe, args in
        if exe == "/bin/launchctl", args.first == "getenv" {
            return ProcessResult(exitCode: 0, stdout: variable.value, stderr: "")
        }
        if exe == "/bin/launchctl", args.first == "setenv" { variable.update { $0 = args.last! } }
        return nil
    }
    _ = try world.install(ComponentRequest(only: ["runtime-installers"]))
    _ = try XcodesSettings(config: world.config, runner: world.runner).configure(shell: false, app: false, dryRun: false)
    let checks = XcodesCompatibilityActions(runner: world.runner).doctor(config: world.config, requireXcodes: false, strict: true).checks
    #expect(checks.contains { $0.status == .fail && $0.label.contains("login") })
    #expect(world.attached.isEmpty)
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    #expect(FileManager.default.fileExists(atPath: world.config.runtimeInstallers))
}

@Test func phaseSevenProfileRollsBackWhenLaunchAgentValidationFails() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["runtime-installers"]))
    let variable = LockedBox("/Prior")
    let runner = EngineRunner { exe, args in
        if exe == "/usr/bin/plutil" { return ProcessResult(exitCode: 1, stdout: "", stderr: "invalid agent") }
        if exe == "/bin/launchctl", args.first == "getenv" {
            return ProcessResult(exitCode: 0, stdout: variable.value, stderr: "")
        }
        if exe == "/bin/launchctl", args.first == "setenv" { variable.update { $0 = args.last! } }
        return nil
    }
    let failure = #expect(throws: CommandError.self) {
        try XcodesCompatibilityActions(runner: runner).installProfile(config: world.config, toolPath: "/tmp/macos-offload",
            load: false, dryRun: false, shell: true)
    }
    #expect(failure?.message.contains("validation failed") == true)
    #expect(variable.value == "/Prior")
    #expect(!FileManager.default.fileExists(atPath: world.config.home + "/.zshrc"))
}

@Test func phaseEightAdoptsPlainFoldersAndGuardsSelection() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["pip","go"]))
    let path = w.config.root + "/Tools/go.noindex"
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(w.attached.isEmpty)
    #expect(w.status().checks.contains { $0.label.contains("go storage") && $0.status == .pass })
    try FileManager.default.moveItem(atPath: path, toPath: path + "-moved")
    #expect(throws: CommandError.self) { try w.actions.reconcile(config: w.config, dryRun: false) }
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(w.status().checks.contains { $0.label.contains("go storage") && $0.status == .fail })
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: w.config.home)
    #expect(throws: CommandError.self) { try w.install() }
    #expect(w.saved()?.components == ["go","pip"])
}

@Test func phaseEightRejectsLinkedStorageBeforeAddingAnything() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["archives"]))
    try FileManager.default.removeItem(atPath: w.config.root + "/Tools")
    try FileManager.default.createSymbolicLink(atPath: w.config.root + "/Tools", withDestinationPath: w.config.home)
    #expect(throws: CommandError.self) { try w.install(ComponentRequest(only: ["go"])) }
    #expect(w.saved()?.components == ["archives"])
    #expect(!FileManager.default.fileExists(atPath: w.config.home + "/go"))
}

@Test func phaseEightToolOnlyDoctorDoesNotRequireXcodeOrReportEmptyVMReady() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["pip"]))
    let doctor = Doctor(runner: w.runner)
    let report = doctor.run(config: w.config, requireShims: false, validateSimctl: false)
    #expect(report.passed)
    #expect(!report.checks.contains { $0.label.contains("DerivedData") })
    _ = try w.install(ComponentRequest(profile: .yolo, only: ["docker"]))
    #expect(w.status().checks.contains { $0.label == "docker storage" && $0.status != .pass })
}

@Test func phaseEightLauncherRollbackAndProtectedUserEdits() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["go"]))
    // macOS has a pip3, so this does not depend on what is installed here.
    let path = w.config.home + "/.local/bin/pip3"
    let failure = EngineRunner { exe,_ in
        if exe == "/usr/bin/plutil" { return ProcessResult(exitCode: 1, stdout: "", stderr: "invalid agent") }
        return nil
    }
    #expect(throws: CommandError.self) {
        try MountActions(runner: failure, state: w.state).install(config: w.config, toolPath: "/tmp/macos-offload",
            scope: .user, load: false, dryRun: false, components: ComponentRequest(only:["pip"]))
    }
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(w.saved()?.components == ["go"])
    _ = try w.install(ComponentRequest(only: ["pip"]))
    try "my own script".write(toFile: path, atomically: true, encoding: .utf8)
    _ = try w.actions.uninstall(components: ComponentRequest(only: ["pip"]), config: w.config, dryRun: false)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "my own script")
}

@Test func phaseNinePlainInstallDoctorChecksOnlyInstalledStorage() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["archives"]))
    let doctor = Doctor(runner: w.runner)
    for strict in [false,true] {
        let report = doctor.run(config: w.config, requireShims: false, validateSimctl: false, strict: strict)
        #expect(!report.checks.contains { $0.label.contains("DeviceSet") || $0.label.contains("DerivedData root") })
        #expect(report.checks.contains { $0.label.contains("archives") })
    }
}

@Test func phaseNineExclusionsOnlyMarkFreshDisposableCaches() throws {
    let w = try ComponentWorld()
    let base = w.config.root + "/Tools"
    try FileManager.default.createDirectory(atPath: base + "/go", withIntermediateDirectories: true)
    _ = try w.install(ComponentRequest(only: ["go","pip","gradle","cargo"]))
    let url = URL(fileURLWithPath: base + "/pip.noindex")
    #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #expect(w.saved()?.toolDirectories?["pip"] == "Tools/pip.noindex")
    for id in ["go","gradle","cargo"] {
        #expect(FileManager.default.fileExists(atPath: base + "/" + id))
        #expect(w.saved()?.toolDirectories?[id] == nil)
    }
    _ = try w.install()
    #expect(w.saved()?.toolDirectories?["pip"] == "Tools/pip.noindex")
}

@Test func phaseNineCacheCannotTakeOverAnotherStoresPath() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["cargo"]))
    let path = w.config.root + "/Tools/go.noindex"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    _ = try w.actions.transferTool("cargo", action: "adopt", path: path, config: w.config, dryRun: false)
    _ = try w.install(ComponentRequest(only: ["go"]))
    #expect(w.saved()?.toolDirectories?["cargo"] == "Tools/go.noindex")
    #expect(w.saved()?.toolDirectories?["go"] == nil)
    #expect(FileManager.default.fileExists(atPath: w.config.root + "/Tools/go"))
}

@Test(arguments: ["image", "mount-parent"])
func preReleaseAgentRejectsLinksAfterInstall(_ mode: String) throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["device-support"]))
    w.detachAll()
    let mount = try #require(Components.mounts(ids: ["device-support"], config: w.config).first)
    let path = mode == "image" ? mount.imagePath : (mount.mountPoint as NSString).deletingLastPathComponent
    try FileManager.default.moveItem(atPath: path, toPath: path + ".real")
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".real")
    #expect(throws: CommandError.self) { try w.lifecycle().reconcile() }
    #expect(w.attached.isEmpty)
}

@Test func preReleaseSleepFlushesToolStoresWithoutImages() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["pip"]))
    let syncer = RecordingSyncer()
    try w.lifecycle(syncer: syncer).sleep()
    #expect(syncer.synced == [w.config.root])
    #expect(w.snapshot()?.lastSleep?.summary.contains("flushed") == true)
}

@Test func preReleasePartialXcodeUninstallRestoresSettings() throws {
    let env = LockedBox("/Prior")
    let w = try ComponentWorld { exe, args in
        if exe == "/bin/launchctl", args.first == "getenv" {
            return ProcessResult(exitCode: 0, stdout: env.value, stderr: "")
        }
        if exe == "/bin/launchctl", args.first == "setenv" { env.update { $0 = args.last! } }
        return nil
    }
    _ = try w.install(ComponentRequest(profile: .yolo, only: ["xcode-apps", "pip"]))
    _ = try XcodesSettings(config: w.config, runner: w.runner).configure(shell: true, app: false, dryRun: false)
    _ = try w.actions.uninstall(components: ComponentRequest(only: ["xcode-apps"]), config: w.config, dryRun: false)
    try w.lifecycle().reconcile()
    #expect(env.value == "/Prior")
    #expect(!FileManager.default.fileExists(atPath: w.config.home + "/.zshrc"))
    #expect(w.saved()?.components == ["pip"])
}

@Test func preReleaseStatusRefusesWrongUUIDForInstallerOnlyProfile() throws {
    let w = try ComponentWorld { _, arguments in
        arguments.starts(with: ["info", "-plist"]) ? diskInfo(["VolumeUUID": "AAAA-1111", "FilesystemType": "apfs"]) : nil
    }
    _ = try w.install(ComponentRequest(only: ["runtime-installers"]))
    try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: w.config.root, volumeUUID: "OTHER",
        components: ["runtime-installers"]), config: w.config, fileManager: .default)
    let report = w.status()
    #expect(!report.passed)
    #expect(report.lifecycle?.state == .blockedWrongVolume)
}

@Test func preReleaseRepairRecreatesOnlyMissingManagedCaches() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["pip"]))
    let path = w.config.root + "/Tools/pip.noindex"
    try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
    #expect(throws: CommandError.self) { try w.lifecycle().reconcile() }
    _ = try w.install()
    #expect(try URL(fileURLWithPath: path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #expect(w.status().passed)
}

@Test func preReleaseStatusFlagsLinkedStorageEvenWhenMountTableMatches() throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["device-support"]))
    let path = try #require(Components.mounts(ids: ["device-support"], config: w.config).first?.imagePath)
    try FileManager.default.moveItem(atPath: path, toPath: path + ".real")
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".real")
    let report = w.status()
    #expect(!report.passed)
    #expect(report.lifecycle?.state == .failed)
}

@Test(arguments: [false, true])
func preReleaseInstallerStorageMustBeADirectoryOnDisk(_ linked: Bool) throws {
    let w = try ComponentWorld()
    _ = try w.install(ComponentRequest(only: ["runtime-installers"]))
    let path = w.config.runtimeInstallers
    try FileManager.default.moveItem(atPath: path, toPath: path + ".real")
    if linked {
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".real")
    }
    let report = w.status()
    #expect(!report.passed)
    #expect(report.lifecycle?.state == .failed)
}
