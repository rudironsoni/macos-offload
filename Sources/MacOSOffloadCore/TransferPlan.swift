import Foundation

extension Components {
    static func installCommand(_ ids: [String]) -> String {
        "macos-offload mounts install\(needsYolo(ids) ? " --profile yolo" : "") --only \(ids.joined(separator: ","))"
    }

    /// These are only installed with `--profile yolo`.
    static func needsYolo(_ ids: [String]) -> Bool { ids.contains { component($0)?.tier == .yolo } }

    static let unplugRisk = "A pull without macos-offload eject can lose the last seconds and damage a file that is being written. "
        + "For a virtual disk that can be everything in it, so quit the programs that use these files before you unplug."

    /// For files that nothing can download or build again. The same for all of them.
    static func lossNotice(_ ids: [String]) -> [String] {
        let yours = all.filter { ids.contains($0.id) && $0.data == .yours }
        guard !yours.isEmpty else { return [] }
        var lines: [String] = ["These files are then only on the SSD:"]
        for component in yours {
            let note: String = component.dataNote ?? component.data.note
            lines.append("  \(component.title) (\(component.id)): \(note)")
        }
        lines.append("  " + unplugRisk)
        lines.append("  A backup that macos-offload makes is on the same SSD.")
        return lines
    }

    static let severalNamesNotice = "Some files have several names (hard links; pnpm, uv and bun use them). They become separate copies and need more space."
}

/// What the SSD holds of a component that is not in use there.
extension MountActions {
    /// Where an install of the component finds its files. Nil for a path that must not be used.
    private func place(_ id: String, _ config: StorageConfig, _ saved: MountConfiguration?) -> String? {
        if let tool = ToolStorage.all.first(where: { $0.id == id }) {
            guard let path = try? tool.directory(config, saved) else { return nil }
            // A new cache gets this name when the usual one is free. See `ToolStorage.prepare`.
            let cache = path + ".noindex"
            return !fileManager.fileExists(atPath: path) && fileManager.fileExists(atPath: cache) ? cache : path
        }
        return id == "runtime-installers" ? config.runtimeInstallers : Components.component(id)?.mounts(config: config).first?.imagePath
    }

    private func holdsFiles(_ path: String, _ config: StorageConfig) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        guard PathMatching.same(parent, config.root) || (try? StorageTransfer.checkPath(parent, below: config.root)) != nil,
              let node = (try? StorageTransfer.info(path)).flatMap({ $0 }) else { return false }
        if node.st_mode & S_IFMT == S_IFREG { return node.st_size > 0 }
        return (try? StorageTransfer.entries(path))?.isEmpty == false
    }

    /// The path of the files that the SSD holds for a component, also while nothing uses them.
    func filesOnSSD(_ id: String, _ config: StorageConfig, _ saved: MountConfiguration?) -> String? {
        place(id, config, saved).flatMap { holdsFiles($0, config) ? $0 : nil }
    }

    /// Why setup and the profiles leave out the component. Nil for one that they take. Files on
    /// the SSD are a reason to take it, but only when its folder on this Mac can be used.
    func leftOut(_ id: String, _ config: StorageConfig, _ saved: MountConfiguration?) -> Components.LeftOut? {
        let reason = Components.leftOut(id, config: config)
        return reason == .empty && filesOnSSD(id, config, saved) != nil ? nil : reason
    }

    /// Whether the SSD has room for this old cache, so that `tools import` takes it.
    func canImport(_ folder: OldCaches.Folder, _ config: StorageConfig, _ saved: MountConfiguration?) -> Bool {
        guard let store = place(folder.id, config, saved) else { return false }
        let part = CacheLayout.all[folder.id]?.first { PathMatching.same(folder.path, config.home + "/" + $0.usual) }
        return !holdsFiles(part.map { store + "/" + $0.place } ?? store, config)
    }

    /// What stays behind of the components that leave an install. Without the SSD that is
    /// unknown, so everything counts.
    func leftBehind(_ ids: [String], _ config: StorageConfig, _ saved: MountConfiguration) -> [String: String] {
        let away = !fileManager.fileExists(atPath: config.root)
        var left: [String: String] = [:]
        for id in ids {
            guard let path = away ? place(id, config, saved) : filesOnSSD(id, config, saved) else { continue }
            left[id] = String(path.dropFirst(config.root.count + 1))
        }
        return left
    }

    /// A folder with a mounted image shows the files of the image, not those of this Mac.
    func localFolderIsEmpty(_ id: String, _ config: StorageConfig) -> Bool {
        let mounts = Components.component(id)?.mounts(config: config) ?? []
        let table = try? state.mounts()
        return mounts.allSatisfy { mount in
            table?.entry(at: mount.mountPoint) != nil || ((try? StorageTransfer.entries(mount.mountPoint)) ?? []).isEmpty
        }
    }

    /// Runtimes come from a folder or from Apple's image, never from both. These are the steps
    /// around the install of one while the other is installed.
    struct RuntimeSwap {
        var first: [String] = []
        /// For the install itself.
        var options = ""
        var last: [String] = []
    }

    /// `adding` is what the same run installs after it printed the steps.
    func runtimeSwap(_ config: StorageConfig, adding: [String] = []) throws -> RuntimeSwap {
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
        let ids = try saved.map { try Components.installedIDs(saved: $0) } ?? []
        let home = PathMatching.same(config.home, NSHomeDirectory()) ? "" : " --home \(config.home.shellQuoted)"
        let place = " --root \(config.root.shellQuoted)" + home
        guard let old = ids.first(where: { ["runtimes", "runtime-image"].contains($0) }) else {
            return RuntimeSwap(options: saved == nil ? place : home)
        }
        let remove = "macos-offload mounts uninstall --only \(old)" + home
        guard ids.count == 1 else { return RuntimeSwap(first: [remove], options: home) }
        // Removing the only component would be a full uninstall, also of what setup adds after it
        // printed this. The download folder has no image and keeps the install alive.
        let keeper = "runtime-installers"
        let isPinned = saved?.pinned?.contains(keeper) == true && !adding.contains(keeper)
        return RuntimeSwap(first: [Components.installCommand([keeper]) + home, remove], options: home,
                           last: isPinned ? ["macos-offload mounts uninstall --only \(keeper)" + home] : [])
    }

    private func swap(for id: String, _ config: StorageConfig, adding: [String] = []) -> RuntimeSwap {
        guard ["runtimes", "runtime-image"].contains(id), let swap = try? runtimeSwap(config, adding: adding), !swap.first.isEmpty else { return RuntimeSwap() }
        return swap
    }

    /// The folder of a tool that an install refuses, because it is a link or a file.
    private func brokenFolder(_ id: String, _ config: StorageConfig, _ saved: MountConfiguration?) -> String? {
        guard ToolStorage.all.contains(where: { $0.id == id }) else { return nil }
        let folder = config.root + "/" + (saved?.toolDirectories?[id] ?? "Tools/" + id)
        return [folder, folder + ".noindex"].first { path in
            guard let node = (try? StorageTransfer.info(path)).flatMap({ $0 }) else { return false }
            return node.st_mode & S_IFMT != S_IFDIR
        }
    }

    /// Restored files can have changed since, and an image that holds anything else stops an
    /// install. Its old copy gets another name first, and stays.
    private func setAside(_ id: String, _ config: StorageConfig) -> (command: String, note: String)? {
        guard !localFolderIsEmpty(id, config), let image = filesOnSSD(id, config, nil), image.hasSuffix(".sparsebundle") else { return nil }
        let base = String(image.dropLast(".sparsebundle".count)) + "-old"
        let endings: [String] = [""] + (2...99).map { "-\($0)" }
        let names: [String] = endings.map { base + $0 + ".sparsebundle" }
        guard let free = names.first(where: { !fileManager.fileExists(atPath: $0) }) else { return nil }
        return ("mv \(image.shellQuoted) \(free.shellQuoted) && ",
                "  This keeps the older copy on the SSD at \(free). Delete it after you check your files.")
    }

    /// The commands that bring back a component whose files are only on the SSD.
    private func waysBack(_ id: String, _ relative: String, _ config: StorageConfig, adding: [String] = []) -> [String] {
        // A folder that the user adopted has to be named again.
        let isOwnFolder = ToolStorage.all.contains { $0.id == id } && ![id, id + ".noindex"].contains { "Tools/" + $0 == relative }
        let adopt = isOwnFolder ? ", then macos-offload tools adopt \(id) \((config.root + "/" + relative).shellQuoted)" : ""
        // Local files cannot join the ones in the image. This keeps them as a backup on the SSD.
        let backup = localFolderIsEmpty(id, config) ? "" : " --backup-only"
        let swap = swap(for: id, config, adding: adding)
        let install = Components.installCommand([id]) + backup + swap.options
        let again = "  To use them again: " + (swap.first + [install] + swap.last).joined(separator: ", then ") + adopt
        let isImage = Components.component(id)?.mounts(config: config).contains { !$0.readOnlyRuntime } == true
        return isImage ? [again, "  To move them to this Mac: run that first, then macos-offload mounts restore --only \(id)"] : [again]
    }

    /// What `uninstall --only` does, for each component.
    func switchedOffNotes(_ ids: [String], left: [String: String], config: StorageConfig, saved: MountConfiguration) -> [String] {
        ids.map { id in
            guard let relative = left[id] else {
                return place(id, config, saved) == nil ? "Turn off \(id). Its folder on the SSD is a link or damaged, and is left as it is."
                    : "Turn off \(id). It has no files on the SSD."
            }
            let isImage = Components.component(id)?.mounts(config: config).isEmpty == false
            let isEmpty = isImage && localFolderIsEmpty(id, config)
            let first = "Turn off \(id). Its files stay on the SSD in \(config.root)/\(relative)"
                + (isEmpty ? ", and its folder on this Mac is empty" : "")
            return ([first] + waysBack(id, relative, config)).joined(separator: "\n")
        }
    }

    /// The components that no profile adds, and how each one gets to the SSD. A component that
    /// was switched off left its files there, so it is not called kept on this Mac.
    func pinnedNotes(_ ids: [String], config given: StorageConfig, saved: MountConfiguration?, adding: [String] = []) -> [String] {
        guard !ids.isEmpty else { return [] }
        let config = effectiveConfig(given)
        let away = !fileManager.fileExists(atPath: config.root)
        let left = (saved?.leftOnSSD ?? [:]).filter { ids.contains($0.key) && (away || holdsFiles(config.root + "/" + $0.value, config)) }
        let kept = ids.filter { left[$0] == nil }
        var notes: [String] = []
        if !kept.isEmpty {
            var lines = ["Kept on this Mac, as you chose: " + kept.joined(separator: ", ")]
            for id in kept where Components.component(id) != nil {
                let migrate = localFolderIsEmpty(id, config) ? "" : " --migrate"
                let swap = swap(for: id, config, adding: adding)
                let aside = setAside(id, config)
                let link = brokenFolder(id, config, saved).map { "delete or rename \($0) first, which is a link or damaged, then " } ?? ""
                let install = (aside?.command ?? "") + Components.installCommand([id]) + migrate + swap.options
                lines.append("  To move \(id) to the SSD: " + link + (swap.first + [install] + swap.last).joined(separator: ", then "))
                if let aside { lines.append(aside.note) } else if let path = filesOnSSD(id, config, nil) { lines.append("  The SSD also still has files of \(id) at \(path)") }
            }
            notes.append(lines.joined(separator: "\n"))
        }
        for (id, relative) in left.sorted(by: { $0.key < $1.key }) {
            let first = "Off, its files are still on the SSD at \(config.root)/\(relative): \(id)"
            notes.append(([first] + waysBack(id, relative, config, adding: adding)).joined(separator: "\n"))
        }
        return notes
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
            let path: String
            do { path = try tool.directory(config, saved) } catch {
                // Nobody knows what is behind a link, so it is neither followed nor a reason to stop.
                plans.append("Stop redirecting \(tool.id). Its folder is not used and left on the SSD as it is, because it is a link or damaged: \(describe(error))")
                continue
            }
            let filled = holdsFiles(path)
            let advice = tool.ownedByProduct
                ? "Move them back in \(tool.id == "docker" ? "Docker Desktop" : "OrbStack") first. If files are still there after that, add --leave-on-ssd."
                : "To copy them back, run macos-offload tools export \(tool.id) PATH first. That keeps the original, so then restore with --leave-on-ssd."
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
    /// What an install sets up: the request without the folders that are linked, not in use or not there.
    func installTarget(_ request: ComponentRequest, config: StorageConfig, installed: [String]) throws -> (target: [String], notes: [String]) {
        let unlinked = try Components.leaveOutLinks(componentPlan(request, config: config), named: request.named, installed: installed, config: config)
        var plan = try Components.leaveOutUnused(unlinked, named: request.named, installed: installed, config: config, environment: environment)
        let saved = try MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)
        let current = effectiveConfig(config)
        for id in plan.target where !request.named.contains(id) && !installed.contains(id) {
            guard let reason = leftOut(id, current, saved) else { continue }
            plan.target.removeAll { $0 == id }
            if case .unusable(let why) = reason { plan.notes.append("Skip \(id): \(why). It stays as it is.") }
        }
        guard !plan.target.isEmpty else { throw CommandError("no component is left to install", exitCode: 64) }
        return plan
    }

    /// Reads only. An error is left to the install itself, which explains it.
    public func installPlan(config: StorageConfig, request: ComponentRequest, policy: LocalDataPolicy) -> TransferPlan {
        let saved = (try? MountLifecycleFiles.loadConfiguration(config: config, fileManager: fileManager)).flatMap { $0 }
        guard let target = try? installTarget(request, config: config, installed: saved?.components ?? []).target,
              let table = try? state.mounts() else { return TransferPlan() }
        let current = effectiveConfig(config)
        let installed = saved.flatMap { try? Components.installedIDs(saved: $0) } ?? []
        let way: String
        switch policy {
        case .migrate: way = "copy to the SSD"
        case .backupOnly: way = "keep only as a backup on the SSD"
        case .requireChoice: way = "choose --migrate or --backup-only"
        }
        var plan = TransferPlan(lines: ["Plan:"])
        var moved: [String] = []
        var severalNames = false
        for id in target {
            guard let component = Components.component(id) else { continue }
            let full = component.mounts(config: config).filter { mount in
                table.entry(at: mount.mountPoint) == nil && !mount.readOnlyRuntime
                    && (try? StorageTransfer.entries(mount.mountPoint))?.isEmpty == false
            }
            guard !full.isEmpty else { continue }
            let sizes = full.map { DiskUsage.measure($0.mountPoint) }
            let bytes = sizes.reduce(Int64(0)) { $0 + $1.bytes }
            severalNames = severalNames || sizes.contains(where: \.severalNames)
            plan.bytes += bytes
            plan.lines.append(Setup.row("\(component.title) (\(id))", bytes) + ", \(way)")
            moved.append(id)
        }
        let rest = target.filter { !moved.contains($0) }
        let new = rest.filter { !installed.contains($0) }
        let old = rest.filter(installed.contains)
        if moved.isEmpty { plan.lines.append("  Nothing to copy") }
        if !old.isEmpty { plan.lines.append("  Already set up, only checked: \(old.joined(separator: ", "))") }
        let used = new.filter { filesOnSSD($0, current, saved) != nil }
        let empty = new.filter { !used.contains($0) }
        if !used.isEmpty { plan.lines.append("  Use the files that are already on the SSD: \(used.joined(separator: ", "))") }
        if !empty.isEmpty { plan.lines.append("  Start empty on the SSD: \(empty.joined(separator: ", "))") }
        let affected = target.filter { moved.contains($0) || new.contains($0) }
        plan.lines += XcodeLocations.places(affected, config: config, runner: runner)
        if let notice = Components.copiesNotice(new, home: config.home) { plan.lines.append(notice) }
        if severalNames { plan.lines.append(Components.severalNamesNotice) }
        if !moved.isEmpty, policy != .requireChoice { plan.lines.append(Self.effort(plan.bytes)) }
        plan.lines += Components.lossNotice(affected)
        if let problem = VMData.orbStackProblem(home: config.home, ids: target, root: current.root) { plan.lines.append("Warning: " + problem.detail) }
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
