import Foundation

extension Components {
    /// "a, b. To add: macos-offload mounts install --only a,b"
    static func toAdd(_ ids: [String]) -> String {
        let risky = ids.contains { component($0)?.tier == .yolo }
        return "\(ids.joined(separator: ", ")). To add: macos-offload mounts install\(risky ? " --profile yolo" : "") --only \(ids.joined(separator: ","))"
    }

    /// For data that nothing can download or build again.
    static func backupNotice(_ ids: [String]) -> String? {
        let names = [ids.contains("archives") ? "Archives" : nil,
                     ids.contains("devices") || ids.contains("test-devices") ? "simulator data" : nil].compactMap { $0 }
        guard let first = names.first else { return nil }
        let title = first.prefix(1).uppercased() + first.dropFirst() + names.dropFirst().map { " and " + $0 }.joined()
        return title + " cannot be made again. The image and its backup are both on this one SSD, "
            + "and a backup of only this Mac no longer covers them. Keep another backup of the SSD."
    }
}

extension MountActions {
    /// What a restore does not bring back. Files of an optional tool that would stay behind stop
    /// a real run until the user accepts it.
    func staysOnSSD(_ ids: [String], config: StorageConfig, saved: MountConfiguration, whole: Bool,
                    accepted: Bool, dryRun: Bool) throws -> [String] {
        // A folder that cannot be read counts as full.
        func holdsFiles(_ path: String) -> Bool {
            if let names = try? StorageTransfer.entries(path) { return !names.isEmpty }
            return fileManager.fileExists(atPath: path)
        }
        var plans: [String] = []
        var stores: [String] = []
        for tool in ToolStorage.all where ids.contains(tool.id) {
            let path = try tool.directory(config, saved)
            let filled = holdsFiles(path)
            let advice = ["docker", "orbstack"].contains(tool.id) ? "Move them back in the product first." : "Use tools export first to copy them back."
            plans.append("Stop redirecting \(tool.id)" + (filled ? " and leave its files on the SSD at \(path). \(advice)" : ". It has no files on the SSD."))
            // The npm cache is optional, but npm downloads it again.
            if filled, tool.tier == .yolo, tool.id != "npm" { stores.append("\(tool.id) (\(path)). \(advice)") }
        }
        if ids.contains("runtime-installers"), holdsFiles(config.runtimeInstallers) {
            plans.append("Runtime installers stay on the SSD at \(config.runtimeInstallers)")
        }
        if whole {
            let apps = ((try? fileManager.contentsOfDirectory(atPath: config.xcodeRoot)) ?? []).sorted()
                .filter { $0.hasSuffix(".app") && holdsFiles(config.xcodeRoot + "/" + $0) }
            plans += apps.map { "\($0) stays on the SSD at \(config.xcodeRoot)/\($0)" }
        }
        guard !stores.isEmpty, !accepted else { return plans }
        guard dryRun else {
            throw CommandError((["A restore would leave these files on the SSD, and this Mac would no longer use them:"]
                + stores.map { "  " + $0 } + ["To restore anyway and leave them there, add --leave-on-ssd. Nothing was changed."]).joined(separator: "\n"), exitCode: 78)
        }
        return plans + ["The real run stops because of these files until you add --leave-on-ssd: " + stores.joined(separator: " ")]
    }
}

/// What an install or restore copies, for the user to read before it starts.
public struct TransferPlan: Equatable, Sendable {
    public var lines: [String] = []
    public var bytes: Int64 = 0
}

extension MountActions {
    /// Reads only. An error is left to the install itself, which explains it.
    public func installPlan(config: StorageConfig, request: ComponentRequest, policy: LocalDataPolicy) -> TransferPlan {
        guard let target = try? componentPlan(request, config: config).target, let table = try? state.mounts() else { return TransferPlan() }
        let saved = (try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)).flatMap { $0 }
        let installed = saved.flatMap { try? Components.installedIDs(saved: $0) } ?? []
        let way: String
        switch policy {
        case .migrate: way = "copy to the SSD"
        case .backupOnly: way = "keep only as a backup on the SSD"
        case .requireChoice: way = "choose --migrate or --backup-only"
        }
        var plan = TransferPlan(lines: ["Plan:"])
        var moved: [String] = []
        for id in target {
            guard let component = Components.component(id) else { continue }
            let full = component.mounts(config: config).filter { mount in
                table.entry(at: mount.mountPoint) == nil && !mount.readOnlyRuntime
                    && (try? StorageTransfer.entries(mount.mountPoint))?.isEmpty == false
            }
            guard !full.isEmpty else { continue }
            let bytes = full.reduce(Int64(0)) { $0 + DiskUsage.bytes($1.mountPoint) }
            plan.bytes += bytes
            plan.lines.append(Setup.row("\(component.title) (\(id))", bytes) + ", \(way)")
            moved.append(id)
        }
        let rest = target.filter { !moved.contains($0) }
        let new = rest.filter { !installed.contains($0) }
        let old = rest.filter(installed.contains)
        if moved.isEmpty { plan.lines.append("  Nothing to copy") }
        if !old.isEmpty { plan.lines.append("  Already set up, only checked: \(old.joined(separator: ", "))") }
        if !new.isEmpty { plan.lines.append("  Start empty on the SSD: \(new.joined(separator: ", "))") }
        guard !moved.isEmpty, policy != .requireChoice else { return plan }
        plan.lines.append(Self.effort(plan.bytes))
        if let notice = Components.backupNotice(moved) { plan.lines.append(notice) }
        return plan
    }

    /// Reads only, like `installPlan`. A dry run lists what stays on the SSD by itself.
    public func restorePlan(config given: StorageConfig, only: [String]?, dryRun: Bool = false) -> TransferPlan {
        guard let saved = (try? MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager)).flatMap({ $0 }),
              let installed = try? Components.installedIDs(saved: saved), let config = try? resolvedConfig(given) else { return TransferPlan() }
        let ids = only ?? installed
        var plan = TransferPlan(lines: ["Plan:"])
        for id in ids {
            guard let component = Components.component(id) else { continue }
            let used = component.mounts(config: config).filter { !$0.readOnlyRuntime }.compactMap { volumeUse($0.mountPoint) }
            guard !used.isEmpty else { continue }
            let bytes = used.reduce(0, +)
            plan.bytes += bytes
            plan.lines.append(Setup.row("\(component.title) (\(id))", bytes) + ", copy to this Mac")
        }
        if plan.bytes == 0 { plan.lines.append("  Nothing to copy") }
        if !dryRun {
            let whole = Set(installed).isSubset(of: ids)
            let stays = (try? staysOnSSD(ids, config: config, saved: saved, whole: whole, accepted: true, dryRun: true)) ?? []
            plan.lines += stays.map { "  " + $0 }
        }
        if plan.bytes > 0 { plan.lines.append(Self.effort(plan.bytes)) }
        if let free = StorageSpace.macFree(home: given.home) { plan.lines.append("Free on this Mac: \(DiskUsage.text(free))") }
        return plan
    }

    private static func effort(_ bytes: Int64) -> String {
        "Total: \(DiskUsage.text(bytes)). Every file is copied and compared, so a large copy can take many minutes. Keep the SSD connected."
    }

    /// "Copy Xcode Archives to the SSD (1 of 3)"
    func report(_ verb: String, _ mount: ManagedMount, _ place: String, of all: [ManagedMount]) {
        guard let onStep else { return }
        let number = (all.firstIndex { $0.id == mount.id } ?? 0) + 1
        onStep("\(verb) \(Components.component(mount.id)?.title ?? mount.id) \(place) (\(number) of \(all.count))")
    }
}
