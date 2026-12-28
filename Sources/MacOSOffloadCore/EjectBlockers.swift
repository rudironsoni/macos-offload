import Darwin
import Foundation

/// `diskutil list -plist`: which volumes leave together when one physical disk is ejected.
struct DiskList: Decodable {
    struct Volume: Decodable {
        let DeviceIdentifier: String
        let MountPoint: String?
    }
    struct Store: Decodable { let DeviceIdentifier: String }
    struct Disk: Decodable {
        let DeviceIdentifier: String
        let Partitions: [Volume]?
        let APFSVolumes: [Volume]?
        let APFSPhysicalStores: [Store]?

        var volumes: [Volume] { (Partitions ?? []) + (APFSVolumes ?? []) }
        /// The disks that hold its data. A container has its stores on another disk.
        var physical: Set<String> {
            guard let stores = APFSPhysicalStores, !stores.isEmpty else { return [DeviceIdentifier] }
            return Set(stores.map { DiskList.whole($0.DeviceIdentifier) })
        }
    }

    let AllDisksAndPartitions: [Disk]

    static func whole(_ device: String) -> String {
        let name = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
        return "disk" + name.dropFirst(4).prefix(while: \.isNumber)
    }

    /// Without a leading "/dev/": the physical disks below this volume, and everything on them.
    func family(of device: String) -> (physical: Set<String>, disks: [Disk]) {
        let name = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
        let own = AllDisksAndPartitions.first { disk in disk.volumes.contains { $0.DeviceIdentifier == name } }
        let physical: Set<String> = own?.physical ?? []
        return (physical, AllDisksAndPartitions.filter { !$0.physical.isDisjoint(with: physical) })
    }

    static func read(_ runner: any CommandRunning) -> DiskList? {
        guard let result = try? runner.run("/usr/sbin/diskutil", arguments: ["list", "-plist"], environment: [:], timeoutSeconds: 10),
              result.succeeded else { return nil }
        return try? PropertyListDecoder().decode(DiskList.self, from: Data(result.stdout.utf8))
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
        let family = DiskList.read(runner)?.family(of: scope.device).disks ?? []
        let siblings = family.flatMap(\.volumes).compactMap(\.MountPoint).filter { $0.hasPrefix("/") && !PathMatching.same($0, scope.volume) }
        let volumes = [scope.volume] + siblings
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

        if let holders = prep.findHolders(on: places, ignoring: stopped ?? []) {
            let advice = prep.advice(holders)
            if !advice.isEmpty { lines.append(advice) }
        } else if stopped == nil {
            throw CommandError("cannot find out which programs use the SSD", exitCode: 75)
        }
        if stopped == nil {
            lines += try prep.sessions(using: scope.mounts)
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
        while true {
            let round: Duration = .seconds(max(1, ejectPatience))
            let failed = engine.release(left, deadline: .now + round).filter { $0.error != nil }
            let closedAny = failed.count < left.count
            if failed.isEmpty || failed.contains(where: { $0.error?.exitCode != 75 }) || giveUp(failed, closedAny) { return failed }
            left = left.filter { mount in failed.contains { $0.id == mount.id } }
        }
    }
}

extension EjectPreparation {
    /// The developer folder for our calls to simctl. Every one of them goes through here.
    static func simctlEnvironment() -> [String: String] { [:] }

    /// Simulators and builds that use these images. Nobody stops them when Finder ejects the SSD.
    func sessions(using mounts: [ManagedMount]) throws -> [String] {
        let ids = Set(mounts.map(\.id))
        let running = try processes().filter { $0.uid == getuid() }
        var lines: [String] = []
        let hasSimulators = mounts.contains { $0.isDeviceSet || $0.isRuntime || $0.id == "xcode-apps" }
        if hasSimulators, running.contains(where: { $0.name.hasPrefix("launchd_sim") }) { lines.append("  shut down the simulators") }
        // Xcode and a build of a Swift package only count while they have a file open there.
        let elsewhere: Set<String> = ["Xcode", "swift-build", "swift-frontend", "swift-test", "xctest"]
        for tool in running where !elsewhere.contains(tool.name) && !ids.isDisjoint(with: Self.components(usedBy: tool)) {
            lines.append("  wait for the build to finish: \(tool.label)")
        }
        return lines
    }
}
