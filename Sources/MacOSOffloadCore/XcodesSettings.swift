import Darwin
import Foundation

/// Only the profile command opts into persistence. A standalone env install
/// remains a session-scoped operation.
struct XcodesSettings {
    let config: StorageConfig
    let runner: CommandRunning
    /// Nil is the one that matches the runner.
    var state: (any MountStateReading)?
    private let domain = "com.xcodesorg.xcodesapp"
    private var record: String { config.applicationSupportDirectory + "/xcodes-settings.json" }
    private let marker = "# >>> macos-offload XCODES_DIRECTORY >>>"
    private let variable = "XCODES_DIRECTORY"

    private struct Saved: Codable {
        let previous: String?
        var installed: String
        var block: String?
        var createdShellFile = false
        var priorApp: [String: String]?
        var installedApp: [String: String]?
        /// The login value set last. It differs from `installed` while the disk has another name.
        var login: String?
        /// Where the block is. Nil is ~/.zshrc, the only place before.
        var shellFile: String?

        /// Set by this tool, for the disk under its old name or its new one.
        func owns(_ value: String?) -> Bool { value != nil && (value == installed || value == login) }
    }

    /// Asks when a shell starts, because the disk can be away or have another name by then.
    private func block(_ directory: String) -> String {
        """

        \(marker)
        for offload_dir in "$(/bin/launchctl getenv XCODES_DIRECTORY)" \(directory.shellQuoted); do
          [ ! -d "$offload_dir" ] || { export XCODES_DIRECTORY="$offload_dir"; break; }
        done
        [ -d "${XCODES_DIRECTORY:-/}" ] || unset XCODES_DIRECTORY
        unset offload_dir
        # <<< macos-offload XCODES_DIRECTORY <<<

        """
    }

    private func write(_ saved: Saved) throws {
        try JSONEncoder().encode(saved).write(to: URL(fileURLWithPath: record), options: .atomic)
    }

    private func shellFile(_ saved: Saved) -> String { saved.shellFile ?? config.home + "/.zshrc" }

    /// The file that zsh reads now, which ZDOTDIR can change.
    private func currentShellFile() -> String {
        ShellSettings(config: config, folder: ShellSettings.folder(config: config, runner: runner)).file
    }

    private func load() throws -> Saved? {
        guard let node = try StorageTransfer.info(record) else { return nil }
        guard node.st_mode & S_IFMT == S_IFREG else { throw CommandError("invalid Xcodes settings record") }
        return try JSONDecoder().decode(Saved.self, from: Data(contentsOf: URL(fileURLWithPath: record)))
    }

    private func invoke(_ exe: String, _ args: [String]) throws -> String {
        let result = try runner.run(exe, arguments: args, environment: [:], timeoutSeconds: 10)
        guard result.succeeded else { throw CommandError("\(exe) \(args.first ?? "") failed: \(result.stderr)", exitCode: 69) }
        return result.stdout
    }

    private func loginValue() throws -> String? {
        let result = try runner.run("/bin/launchctl", arguments: ["getenv", variable], environment: [:])
        guard result.succeeded || (result.exitCode == 1 && result.stderr.isEmpty) else {
            throw CommandError("cannot read launchd XCODES_DIRECTORY")
        }
        let value = result.stdout.trimmingCharacters(in: .newlines)
        return value.isEmpty ? nil : value
    }

    func closed() throws {
        if try EjectPreparation(runner: runner).processes().contains(where: {
            $0.uid == getuid() && ($0.path as NSString).lastPathComponent == "Xcodes"
        }) { throw CommandError("quit Xcodes.app before changing preferences", exitCode: 75) }
    }

    private func preferences() throws -> [String: String] {
        let result = try runner.run("/usr/bin/defaults", arguments: ["export", domain, "-"], environment: [:])
        if !result.succeeded {
            let domains = try invoke("/usr/bin/defaults", ["domains"])
            guard !domains.contains(domain) else { throw CommandError("cannot read Xcodes.app preferences") }
            return [:]
        }
        let object = try PropertyListSerialization.propertyList(from: Data(result.stdout.utf8), format: nil)
        guard let dict = object as? [String: Any] else { throw CommandError("invalid Xcodes.app preferences") }
        var copy: [String: String] = [:]
        for key in ["installPath", "localPath"] where dict[key] != nil {
            guard let value = dict[key] as? String else { throw CommandError("unexpected Xcodes.app \(key)") }
            copy[key] = value
        }
        return copy
    }

    private func shellText(_ rc: String) throws -> String {
        guard let node = try StorageTransfer.info(rc) else { return "" }
        guard node.st_mode & S_IFMT == S_IFREG, node.st_nlink == 1, node.st_uid == getuid() else {
            throw CommandError("refusing to edit a linked or unowned file: \(rc)", exitCode: 78)
        }
        return try String(contentsOfFile: rc, encoding: .utf8)
    }

    func configure(shell: Bool, app: Bool, dryRun: Bool,
                   registerRollback: (@escaping () throws -> Void) -> Void = { _ in }) throws -> [String] {
        let directory = try config.appsDirectory()
        let before = try load()
        let rc = before?.block == nil ? (shell ? currentShellFile() : "") : before.map(shellFile) ?? ""
        let plan = ["/bin/launchctl setenv XCODES_DIRECTORY \(directory.shellQuoted)",
                    "export XCODES_DIRECTORY=\(directory.shellQuoted)", "Refresh XCODES_DIRECTORY at login"]
            + (shell ? ["Manage a marked block in \(rc)"] : []) + (app ? ["Set Xcodes.app installPath and localPath"] : [])
        guard !dryRun else { return plan }
        var saved = try before ?? Saved(previous: loginValue(), installed: directory)
        guard saved.installed == directory || saved.login == directory else { throw CommandError("remove the old Xcodes settings before changing directories") }
        var updated: String?
        if shell {
            let text = try shellText(rc)
            let new = block(saved.installed)
            if let old = saved.block {
                guard text.contains(old) else { throw CommandError("managed .zshrc block changed, preserving your edits") }
                if old != new { updated = text.replacingOccurrences(of: old, with: new) }
            } else {
                guard !text.contains(marker) else { throw CommandError("unexpected macos-offload block in .zshrc") }
                saved.createdShellFile = try StorageTransfer.info(rc) == nil
                saved.shellFile = rc
                updated = text + new
            }
            saved.block = new
        }
        if app {
            try closed()
            let current = try preferences()
            if let installed = saved.installedApp, installed != current { throw CommandError("Xcodes.app settings changed, preserving your edits") }
            saved.priorApp = saved.priorApp ?? current
            let downloads = config.xcodeRoot + "/XcodesDownloads"
            try StorageTransfer.checkPath(downloads, below: config.root)
            try FileManager.default.createDirectory(atPath: downloads, withIntermediateDirectories: true)
            saved.installedApp = ["installPath": directory, "localPath": downloads]
        }
        try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
        saved.login = directory
        try write(saved)
        do {
            if let updated { try updated.write(toFile: rc, atomically: true, encoding: .utf8) }
            if app, let values = saved.installedApp {
                for (key, value) in values {
                    try closed()
                    _ = try invoke("/usr/bin/defaults", ["write", domain, key, "-string", value])
                }
                guard try preferences() == values else { throw CommandError("could not verify Xcodes.app preferences") }
            }
            try setLogin(directory)
            registerRollback { try restore(saved, keeping: before) }
        } catch {
            let original = error
            do { try restore(saved, keeping: before) }
            catch {
                throw CommandError("Xcodes settings failed (\(original)). Rollback also failed (\(error)). Close Xcodes.app and retry xcodes uninstall-profile.")
            }
            throw original
        }
        return plan
    }

    /// The configuration with the root of today, while the Xcode folder of this install is there.
    /// Throws on another disk, and while the folder is only the empty one below an image.
    func ready() throws -> StorageConfig {
        let actions = MountActions(runner: runner, state: state)
        let current = try actions.quickConfig(config)
        let directory = try current.appsDirectory()
        if directory == current.appMount {
            _ = try actions.verifiedMountedIDs(mounts: Components.mounts(ids: ["xcode-apps"], config: current))
        }
        guard FileManager.default.fileExists(atPath: directory) else {
            throw CommandError("\(directory) is not there", exitCode: 69)
        }
        return current
    }

    /// Sets the login value while the folder is there. Without the disk the old value comes back,
    /// so that no program gets a path that leads nowhere. An error counts as no disk.
    func refresh() throws {
        guard var saved = try load() else { return }
        guard let directory = try? ready().appsDirectory() else {
            if try saved.owns(loginValue()) { try setLogin(saved.owns(saved.previous) ? nil : saved.previous) }
            return
        }
        if saved.login != directory {
            saved.login = directory
            try write(saved)
        }
        try setLogin(directory)
    }

    private func setLogin(_ value: String?) throws {
        guard try loginValue() != value else { return }
        _ = try invoke("/bin/launchctl", value.map { ["setenv", variable, $0] } ?? ["unsetenv", variable])
    }

    func remove(dryRun: Bool) throws -> [String] {
        guard let saved = try load() else { return [] }
        let plan = ["Restore prior Xcodes login, shell and application settings"]
        guard !dryRun else { return plan }
        try restore(saved, keeping: nil)
        return plan
    }

    /// Everything that makes `remove` refuse. Ask before detaching images, not after.
    func requireRemovable() throws {
        guard let saved = try load() else { return }
        if saved.installedApp != nil {
            try closed()
            _ = try preferences()
        }
        if let block = saved.block { _ = try managedRange(of: block, in: shellText(shellFile(saved))) }
        _ = try loginValue()
    }

    private func managedRange(of block: String, in text: String) throws -> Range<String.Index>? {
        if let range = text.range(of: block) { return range }
        guard !text.contains(marker) else { throw CommandError("managed .zshrc block changed, preserving your edits") }
        return nil
    }

    private func restore(_ saved: Saved, keeping before: Saved?) throws {
        if let installed = saved.installedApp, before?.installedApp == nil {
            try closed()
            let actual = try preferences()
            for key in ["installPath", "localPath"] where actual[key] == installed[key] {
                try closed()
                if let old = saved.priorApp?[key] {
                    _ = try invoke("/usr/bin/defaults", ["write", domain, key, "-string", old])
                } else {
                    _ = try invoke("/usr/bin/defaults", ["delete", domain, key])
                }
            }
        }
        if let block = saved.block, before?.block != block {
            let rc = shellFile(saved)
            let text = try shellText(rc)
            if let range = try managedRange(of: block, in: text) {
                var clean = text
                clean.replaceSubrange(range, with: before?.block ?? "")
                if clean.isEmpty && saved.createdShellFile { try FileManager.default.removeItem(atPath: rc) }
                else { try clean.write(toFile: rc, atomically: true, encoding: .utf8) }
            }
        }
        if let before {
            try write(before)
            return
        }
        let actual = try loginValue()
        let current = try config.appsDirectory()
        if saved.owns(actual) || actual == current { try setLogin(saved.previous) }
        try FileManager.default.removeItem(atPath: record)
    }

    func checks(strict: Bool) -> [DoctorCheck] {
        do {
            let saved = try load()
            let directory = try config.appsDirectory()
            let value = try saved == nil ? nil : loginValue()
            let present = (try? ready()) != nil
            let login = try saved.map { present ? value == directory : !$0.owns(value) } == true
                && FileManager.default.fileExists(atPath: config.mountUserLaunchAgentPath)
                && MountActions(runner: runner).agentIsLoaded(config: config)
            var checks = [DoctorCheck(login ? .pass : (strict ? .fail : .warn), "XCODES_DIRECTORY login persistence",
                                      detail: login ? (present ? "configured" : "cleared until the SSD is back") : "run xcodes install-profile and start the user agent")]
            if let saved, let old = saved.block {
                let file = shellFile(saved)
                let label = "Managed .zshrc block matches Xcodes directory"
                if try !shellText(file).contains(old) {
                    checks.append(DoctorCheck(.fail, label, detail: "the block in \(file) was changed"))
                } else if !PathMatching.same(file, currentShellFile()) {
                    checks.append(DoctorCheck(.warn, label, detail: "zsh no longer reads \(file). "
                        + "Run macos-offload xcodes uninstall-profile, then macos-offload xcodes install-profile --shell"))
                } else if old != block(saved.installed) {
                    checks.append(DoctorCheck(.warn, label, detail: "it keeps the path when the SSD is away. "
                        + "Run macos-offload xcodes install-profile --shell"))
                } else {
                    checks.append(DoctorCheck(.pass, label, detail: file))
                }
            }
            if let expected = saved?.installedApp {
                let matches = try preferences() == expected && expected["installPath"] == config.appsDirectory()
                    && expected["localPath"] == config.xcodeRoot + "/XcodesDownloads"
                checks.append(DoctorCheck(matches ? .pass : .fail, "Xcodes.app install and download preferences",
                    detail: matches ? nil : "quit Xcodes.app, then run macos-offload xcodes install-profile --app"))
            } else {
                checks.append(DoctorCheck(.pass, "Xcodes.app preferences unmanaged", detail: "opt in with --app"))
            }
            return checks
        } catch { return [DoctorCheck(.fail, "Xcodes.app and login settings", detail: String(describing: error))] }
    }
}
