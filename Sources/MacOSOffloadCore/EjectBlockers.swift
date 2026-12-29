import Darwin
import Foundation
import IOKit

/// Which volumes leave together when one physical disk is ejected. From the I/O Registry:
/// `diskutil list` waits as long as macOS waits for our answer to an eject.
enum DiskFamily {
    /// "disk7s1" for "/dev/disk7s1".
    static func name(_ device: String) -> String { device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device }

    /// The disk itself and every disk below it: "disk7s1", "disk7", "disk6s2", "disk6".
    static func chain(_ device: String) -> [String] {
        let start = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name(device)))
        guard start != 0 else { return [] }
        var names: [String] = []
        var current: io_registry_entry_t = start
        while current != 0 {
            let value = IORegistryEntryCreateCFProperty(current, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            if let own = value as? String { names.append(own) }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            current = result == KERN_SUCCESS ? parent : 0
        }
        return names
    }

    /// The other volumes on the same physical disk.
    static func siblings(of device: String, in mounts: [MountEntry]) -> [MountEntry] {
        guard let physical = chain(device).last else { return [] }
        return mounts.filter { $0.device.hasPrefix("/dev/disk") && name($0.device) != name(device) && chain($0.device).last == physical }
    }
}

/// What has to leave with the SSD.
struct EjectScope {
    /// The mount point of the SSD and its device.
    let volume: String
    let device: String
    /// Our images that are mounted now.
    let mounts: [ManagedMount]
    /// Every image of this install.
    let installed: [ManagedMount]
    let config: StorageConfig
    let saved: MountConfiguration
}

extension MountActions {
    /// The components whose virtual machine has its disk on the SSD.
    func machines(on volume: String, home: String, saved: MountConfiguration) -> [String] {
        // These products move their disk themselves, so only their own settings say where it is.
        let products = ["docker", "orbstack"]
        return (saved.components ?? []).filter { !products.contains($0) } + products.filter { id in
            guard let data = VMData.location(id, home: home) else { return false }
            return PathMatching.same(data, volume) || PathMatching.isDescendant(data, of: volume)
        }
    }

    /// Who keeps the SSD in use, one line for each with what to do about it. Empty when nobody does.
    /// `stopped` are the folders whose programs `macos-offload eject` stops itself. Without it nothing
    /// is stopped, so simulators and builds count too, and no answer in time is an error.
    func blockers(_ scope: EjectScope, stopped: [String]?, prep: EjectPreparation) throws -> String {
        let table = try state.mounts()
        let volumes = [scope.volume] + diskSiblings(scope.device, table).map(\.mountPoint)
        // lsof knows a volume only by the exact name in the mount table.
        let places = volumes + scope.mounts.compactMap { table.entry(at: $0.mountPoint)?.mountPoint }
        var lines: [String] = []

        for attachment in try state.attachments() {
            let isOurs = scope.installed.contains { mount in ![attachment].attachments(of: mount, probe: probe).isEmpty }
            guard !isOurs, volumes.contains(where: { PathMatching.isDescendant(attachment.imagePath, of: $0) }) else { continue }
            let name = (attachment.imagePath as NSString).lastPathComponent
            let place = attachment.mountPoints.first ?? attachment.wholeDisk ?? "an unknown device"
            lines.append("  eject it: \(name) at \(place)")
        }
        for nested in scope.mounts.flatMap({ table.nested(under: $0.mountPoint) }) {
            lines.append("  eject it: the volume at \(nested.mountPoint)")
        }

        let use = prep.diskUse(on: places)
        if let use {
            let advice = prep.advice(prep.holders(use, ignoring: stopped ?? []))
            if !advice.isEmpty { lines.append(advice) }
        } else if stopped == nil {
            throw CommandError("cannot find out which programs use the SSD", exitCode: 75)
        }
        if stopped == nil, let use {
            lines += try prep.sessions(using: scope.mounts, use: use)
            do { try prep.requireStoppedVMs(machines(on: scope.volume, home: scope.config.home, saved: scope.saved)) }
            catch let error as CommandError where error.exitCode == 75 {
                try PowerWindow.check()
                lines.append("  " + error.message)
            }
            try PowerWindow.check()
        }
        return lines.joined(separator: "\n")
    }

    /// Closes the images and goes on with the ones that are left until `giveUp` says stop. It gets
    /// what is left and whether this round closed any. Something other than "busy" ends it at once.
    func closeImages(
        _ mounts: [ManagedMount], flusher: MountFlusher, giveUp: ([ManagedRelease.Outcome], Bool) -> Bool
    ) -> [ManagedRelease.Outcome] {
        var engine = release
        engine.flusher = flusher
        var left = mounts
        var hasEndedHelper = false
        while true {
            let round: Duration = .seconds(max(1, ejectPatience))
            let failed = engine.release(left, deadline: .now + round).filter { $0.error != nil }
            let closedAny = failed.count < left.count
            if failed.isEmpty || failed.contains(where: { $0.error?.exitCode != 75 }) || giveUp(failed, closedAny) { return failed }
            left = left.filter { mount in failed.contains { $0.id == mount.id } }
            if !hasEndedHelper, left.contains(where: \.isRuntime) { hasEndedHelper = endSimulatorHelper() }
        }
    }

    /// SimLaunchHost keeps a library of each runtime open that a simulator ran from, also when no
    /// simulator runs any more. macOS starts it again when it needs it. Every simulator of this
    /// user has the same one, so it stays while any of them runs. False when there was none to end.
    private func endSimulatorHelper() -> Bool {
        guard let running = try? EjectPreparation(runner: runner).processes().filter({ $0.uid == getuid() }),
              !running.contains(where: \.isSimulator) else { return false }
        let helpers = running.map(\.name).filter { $0.hasPrefix("SimLaunchHost.") }
        for helper in helpers {
            let service = "user/\(getuid())/com.apple.CoreSimulator." + helper.replacingOccurrences(of: ".", with: "-")
            _ = try? runner.run("/bin/launchctl", arguments: ["kill", "SIGKILL", service], environment: [:], timeoutSeconds: 10)
        }
        return !helpers.isEmpty
    }

    /// What keeps a runtime while no program of the user has a file open there: a simulator, or work of
    /// macOS that runs from it and cannot be stopped without an administrator.
    func systemWork(in mounts: [ManagedMount]) -> String? {
        let runtimes = mounts.filter(\.isRuntime).map(\.mountPoint)
        let prep = EjectPreparation(runner: runner)
        guard !runtimes.isEmpty, let running = try? prep.processes() else { return nil }
        let keepsHelper = running.contains { $0.isSimulator && $0.uid == getuid() } && running.contains { $0.name.hasPrefix("SimLaunchHost.") && $0.uid == getuid() }
        if keepsHelper || prep.runsSimulator(from: runtimes, running) {
            return "A running simulator keeps the simulator runtimes in use. Shut down the simulators and try again."
        }
        let work = running.filter { tool in runtimes.contains { PathMatching.isDescendant(tool.path, of: $0) } }
        guard !work.isEmpty else { return nil }
        return "macOS is still preparing a simulator runtime: \(work.map(\.label).joined(separator: ", ")). Try again in a few minutes."
    }
}

extension MountActions {
    /// For everything that asks simctl.
    func preparation(_ config: StorageConfig, mounts: [ManagedMount]) -> EjectPreparation {
        var prep = EjectPreparation(runner: runner, profiles: mounts.profileArguments(config))
        prep.developer = { [runner, xcodes] in EjectPreparation.simctlEnvironment(config, runner: runner, places: xcodes) }
        return prep
    }
}

extension EjectPreparation {
    /// The developer folder for our calls to simctl. Every one of them goes through here. Nil without
    /// an Xcode: then no simulator runs, and macOS would only offer to install its tools.
    static func simctlEnvironment(_ config: StorageConfig, runner: CommandRunning, places: XcodePlaces) -> [String: String]? {
        LocalXcode.developerFolder(config: config, runner: runner, places: places).map { ["DEVELOPER_DIR": $0] }
    }

    /// Simulators and builds that use these images. Nobody stops them when Finder ejects the SSD.
    func sessions(using mounts: [ManagedMount], use: DiskUse) throws -> [String] {
        let ids = Set(mounts.map(\.id))
        let running = use.running.filter { $0.uid == getuid() }
        var lines: [String] = []
        // A simulator that keeps everything on the Mac is not in the way.
        if try hasSimulator(use, folders: mounts.filter(\.isDeviceSet).map(\.mountPoint)) { lines.append("  shut down the simulators") }
        // `macos-offload eject` stops it, and nobody else does.
        for app in running where app.path.contains("/Simulator.app/") && use.used[app.pid] != nil { lines.append("  quit it: \(app.label)") }
        // Xcode and a build of a Swift package only count while they have a file open there.
        let elsewhere: Set<String> = ["Xcode", "swift-build", "swift-frontend", "swift-test", "xctest"]
        for tool in running where !elsewhere.contains(tool.name) && !ids.isDisjoint(with: Self.components(usedBy: tool)) {
            lines.append("  wait for the build to finish: \(tool.label)")
        }
        return lines
    }
}
