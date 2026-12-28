import Darwin
import Foundation

public enum CheckStatus: String, Codable, Sendable {
    case pass = "PASS"
    case warn = "WARN"
    case fail = "FAIL"
    /// The SSD is not connected or locked. Not a fault, and nothing on it can be checked.
    case offline = "OFFLINE"
}

public struct DoctorCheck: Codable, Equatable, Sendable {
    public let status: CheckStatus
    public let label: String
    public let detail: String?
    /// True for something on this Mac, which no other check explains. It shows also while a mount
    /// has failed. Not part of the JSON.
    var isAboutThisMac = false

    private enum CodingKeys: CodingKey { case status, label, detail }

    public init(_ status: CheckStatus, _ label: String, detail: String? = nil) {
        self.status = status
        self.label = label
        self.detail = detail
    }

    public var humanLine: String {
        if status == .offline { return "\(status.rawValue) \(label)" }
        if let detail, !detail.isEmpty {
            return "\(status.rawValue) \(label): \(detail)"
        }
        return "\(status.rawValue) \(label)"
    }
}

public struct DoctorReport: Codable, Equatable, Sendable {
    public let checks: [DoctorCheck]
    public internal(set) var space: StorageSpace?
    public internal(set) var usage: SSDUsage?
    /// Only read when simctl is checked.
    public internal(set) var runtimes: SimulatorRuntimeSpace?

    public var failureCount: Int {
        checks.filter { $0.status == .fail }.count
    }

    public var warningCount: Int {
        checks.filter { $0.status == .warn }.count
    }

    public var isOffline: Bool {
        checks.contains { $0.status == .offline }
    }

    public var passed: Bool {
        failureCount == 0 && !isOffline
    }

    public var exitCode: Int32 {
        isOffline ? 69 : passed ? 0 : 1
    }

    public init(checks: [DoctorCheck]) {
        self.checks = checks
    }
}

public struct Doctor {
    private let runner: CommandRunning
    private let fileManager: FileManager
    private let actions: MountActions

    public init(runner: CommandRunning = SystemCommandRunner(), fileManager: FileManager = .default, actions: MountActions? = nil) {
        self.runner = runner
        self.fileManager = fileManager
        self.actions = actions ?? MountActions(runner: runner, fileManager: fileManager)
    }

    public func run(
        config given: StorageConfig,
        requireShims: Bool,
        validateSimctl: Bool,
        strict: Bool = false
    ) -> DoctorReport {
        var checks: [DoctorCheck] = []
        var unavailable: [String] = []

        let saved: MountConfiguration?
        do {
            try MountOperation.requireClear(given)
            saved = try MountLifecycleFiles.loadConfiguration(config: given, fileManager: fileManager)
        } catch {
            return DoctorReport(checks: [DoctorCheck(.fail, "Saved installation", detail: actions.describe(error))])
        }
        // Images that cannot be listed have a check of their own.
        if let missing = try? actions.missingSavedState(given) { checks.append(missing.check) }
        let onlyTools = saved?.components?.allSatisfy { Self.isTool($0, config: given) } == true
        if let warning = XcodesCompatibilityActions(runner: runner).selectionWarning(given) { checks.append(warning) }
        let config: StorageConfig
        do {
            config = try actions.resolvedConfig(given)
        } catch {
            let offline = actions.offlineCheck(error, config: given)
            checks.append(offline ?? DoctorCheck(.fail, "External SSD identity", detail: actions.describe(error)))
            return DoctorReport(checks: checks + actions.localChecks(config: given))
        }
        checks.append(pathExists(config.root, label: "External SSD exists"))
        if saved == nil, !requireShims, fileManager.fileExists(atPath: config.root), !fileManager.fileExists(atPath: config.xcodeRoot) {
            return DoctorReport(checks: checks + [DoctorCheck(.fail, "Not set up yet", detail: "run macos-offload setup")])
        }
        if saved == nil {
            // Legacy init creates these auxiliary paths. A mount-only install does not.
            checks.append(pathExists(config.xcodeRoot, label: "External Xcode root exists"))
            checks.append(pathExists(config.derivedData, label: "DerivedData root exists"))
            checks.append(pathExists(config.packageCache, label: "Package cache root exists"))
            checks.append(pathExists(config.tmp, label: "External tmp root exists"))
            checks.append(tmpWritable(config.tmp))
            checks += deviceMountChecks(config: config)
            if strict { checks += strictStorageChecks(config: config) }
        } else if saved?.components?.contains("devices") == false, !onlyTools {
            checks.append(DoctorCheck(.pass, "CoreSimulator Devices is not managed by this install"))
        }
        if saved != nil || strict {
            checks += actions.mountChecks(config: config, scope: strict ? .all : .user, includeLaunchd: strict || saved != nil,
                                          unavailable: &unavailable)
        }
        if let saved {
            checks += actions.writeChecks(config: config)
            checks += XcodeLocations.places(saved.components ?? Components.classicIDs, config: config, runner: runner)
                .map { DoctorCheck(.warn, "Xcode is set to another folder", detail: $0) }
        }

        if requireShims {
            for (path, name) in [(config.xcrunShim, "xcrun"), (config.simctlShim, "simctl"), (config.xcodebuildShim, "xcodebuild")] {
                let tool = shimToolCheck(path, name: name)
                // A link to a missing tool is there. The second check says what is wrong with it.
                checks.append(tool?.status == .fail ? DoctorCheck(.pass, "\(name) wrapper exists", detail: path)
                    : executableExists(path, label: "\(name) wrapper exists"))
                if let tool { checks.append(tool) }
            }
        }

        if validateSimctl && !onlyTools {
            let profiles = (try? ManagedMounts.installed(config: config).profileArguments(config)) ?? []
            checks.append(simctlCheck(profiles: profiles, arguments: ["list", "runtimes"], label: "simctl runtimes responds"))
            checks.append(simctlCheck(profiles: profiles, arguments: ["list", "devices", "available"], label: "simctl devices responds"))
        }

        var report = DoctorReport(checks: checks)
        report.space = actions.space(config: config, unavailable: unavailable)
        report.usage = actions.ssdUsage(config: config, unavailable: unavailable)
        if validateSimctl, !onlyTools { report.runtimes = SimulatorRuntimeSpace.read(runner) }
        guard saved != nil, report.passed else { return report }
        // This run is the check that the macOS update asked for.
        try? DoctorRecord.write(given)
        var current = DoctorReport(checks: checks.filter { $0.label != MountActions.macOSUpdated })
        current.space = report.space
        current.usage = report.usage
        current.runtimes = report.runtimes
        return current
    }

    /// Neither Xcode nor simulators use it. The images of tools are all in one folder.
    private static func isTool(_ id: String, config: StorageConfig) -> Bool {
        guard id != "runtime-installers", let component = Components.component(id) else { return false }
        return component.mounts(config: config).allSatisfy { $0.imagePath.hasPrefix(config.root + "/Tools/") }
    }

    /// A shim whose tool is gone runs the real command with no check at all. That keeps
    /// builds working, and it must not look healthy.
    private func shimToolCheck(_ path: String, name: String) -> DoctorCheck? {
        let link = ToolLaunchers.isLauncher(path) ? try? fileManager.destinationOfSymbolicLink(atPath: path) : nil
        guard let tool = link ?? (try? String(contentsOfFile: path, encoding: .utf8)).flatMap(ShimTemplates.toolPath(inShim:)) else {
            return nil
        }
        if fileManager.isExecutableFile(atPath: tool) {
            return DoctorCheck(.pass, "\(name) wrapper calls macos-offload", detail: tool)
        }
        return DoctorCheck(
            .fail,
            "\(name) wrapper calls macos-offload",
            detail: "\(tool) is missing, so the wrapper runs the real \(name) unchecked; run macos-offload install-shims again"
        )
    }

    private func pathExists(_ path: String, label: String) -> DoctorCheck {
        if fileManager.fileExists(atPath: path) {
            return DoctorCheck(.pass, label, detail: path)
        }
        return DoctorCheck(.fail, label.replacingOccurrences(of: " exists", with: " missing"), detail: path)
    }

    private func executableExists(_ path: String, label: String) -> DoctorCheck {
        if fileManager.isExecutableFile(atPath: path) {
            return DoctorCheck(.pass, label, detail: path)
        }
        return DoctorCheck(.fail, label.replacingOccurrences(of: " exists", with: " missing"), detail: path)
    }

    private func tmpWritable(_ path: String) -> DoctorCheck {
        guard fileManager.isWritableFile(atPath: path) else {
            return DoctorCheck(.fail, "External tmp is not writable", detail: path)
        }

        let probe = "\(path)/doctor.\(UUID().uuidString)"
        do {
            try "ok".write(toFile: probe, atomically: true, encoding: .utf8)
            try? fileManager.removeItem(atPath: probe)
            return DoctorCheck(.pass, "External tmp is writable")
        } catch {
            return DoctorCheck(.fail, "External tmp mktemp failed", detail: error.localizedDescription)
        }
    }

    private func deviceMountChecks(config: StorageConfig) -> [DoctorCheck] {
        // An install that left the simulators on the Mac has nothing to check here.
        let installed: [ManagedMount]
        do {
            installed = try ManagedMounts.installed(config: config, fileManager: fileManager)
        } catch {
            return [DoctorCheck(.fail, "Saved configuration is usable", detail: (error as? CommandError)?.message ?? error.localizedDescription)]
        }
        guard installed.contains(where: { $0.mountPoint == config.deviceMount }) else {
            return [DoctorCheck(.pass, "CoreSimulator Devices is not managed by this install")]
        }
        guard let mountOutput = try? runner.run("/sbin/mount", arguments: [], environment: [:]),
              mountOutput.succeeded else {
            return [DoctorCheck(.fail, "Could not inspect mounts")]
        }

        guard let mountLine = TextParsers.mountLine(for: config.deviceMount, in: mountOutput.stdout) else {
            return [DoctorCheck(.fail, "CoreSimulator Devices is not mounted at \(config.deviceMount)")]
        }

        var checks = [DoctorCheck(.pass, "CoreSimulator Devices is mounted", detail: mountLine)]

        let attachments: [DiskImageAttachment]
        do {
            attachments = try attachedImages()
        } catch {
            // Unknown is not "not attached": say what could not be read.
            checks.append(Self.unlistableImagesCheck(error))
            return checks
        }
        if !attachments.attachments(of: config.deviceStoreImage).isEmpty {
            checks.append(DoctorCheck(.pass, "CoreSimulator Devices uses managed sparsebundle backend", detail: config.deviceStoreImage))
            return checks
        }

        if (try? VolumeInfo.read(config.deviceMount, runner: runner))?.VolumeName == config.apfsDeviceVolumeName {
            if mountLine.contains("noowners") {
                checks.append(DoctorCheck(.fail, "CoreSimulator Devices APFS volume is mounted noowners"))
            } else {
                checks.append(
                    DoctorCheck(
                        .fail,
                        "CoreSimulator Devices uses unsupported direct APFS volume",
                        detail: "mount \(config.deviceStoreImage) at \(config.deviceMount)"
                    )
                )
            }
        } else {
            checks.append(
                DoctorCheck(
                    .fail,
                    "CoreSimulator Devices mount is not the managed sparsebundle backend",
                    detail: config.deviceStoreImage
                )
            )
        }

        return checks
    }

    private func strictStorageChecks(config: StorageConfig) -> [DoctorCheck] {
        var checks: [DoctorCheck] = []

        let attachments: [DiskImageAttachment]
        do {
            attachments = try attachedImages()
        } catch {
            return [Self.unlistableImagesCheck(error)]
        }
        let isAttached = !attachments.attachments(of: config.deviceStoreImage).isEmpty
        checks.append(sparsebundleCheck(path: config.deviceStoreImage, label: "DeviceSet sparsebundle", isAttached: isAttached))
        checks.append(mountedAPFSCheck(mountPoint: config.deviceMount, label: "CoreSimulator Devices filesystem is APFS"))

        if isAttached {
            checks.append(DoctorCheck(.pass, "DeviceSet sparsebundle is attached", detail: config.deviceStoreImage))
        } else {
            checks.append(DoctorCheck(.fail, "DeviceSet sparsebundle is not attached", detail: config.deviceStoreImage))
        }

        return checks
    }

    private func sparsebundleCheck(path: String, label: String, isAttached: Bool) -> DoctorCheck {
        guard fileManager.fileExists(atPath: path) else {
            return DoctorCheck(.fail, "\(label) missing", detail: path)
        }

        if isAttached {
            return DoctorCheck(.pass, "\(label) is readable", detail: "\(path) is already attached")
        }

        do {
            let command = DiskImageTool(runner: runner).infoCommand(imagePath: path)
            let result = try runner.run(command[0], arguments: Array(command.dropFirst()), environment: [:])
            guard result.succeeded else {
                return DoctorCheck(.fail, "\(label) is not a readable disk image", detail: commandDetail(result))
            }

            let output = [result.stdout, result.stderr].joined(separator: "\n")
            if output.localizedCaseInsensitiveContains("sparse") || path.hasSuffix(".sparsebundle") {
                return DoctorCheck(.pass, "\(label) is readable", detail: path)
            }
            return DoctorCheck(.fail, "\(label) is not reported as a sparse image", detail: path)
        } catch {
            return DoctorCheck(.fail, "\(label) imageinfo failed", detail: error.localizedDescription)
        }
    }

    private func mountedAPFSCheck(mountPoint: String, label: String) -> DoctorCheck {
        do {
            let result = try runner.run("/usr/sbin/diskutil", arguments: VolumeInfo.command(mountPoint), environment: [:])
            guard result.succeeded else {
                return DoctorCheck(.fail, label, detail: commandDetail(result))
            }

            if VolumeInfo(result)?.isAPFS == true {
                return DoctorCheck(.pass, label)
            }
            return DoctorCheck(.fail, label, detail: "diskutil did not report APFS for \(mountPoint)")
        } catch {
            return DoctorCheck(.fail, label, detail: error.localizedDescription)
        }
    }

    private func plistLint(path: String, label: String) -> DoctorCheck {
        guard fileManager.fileExists(atPath: path) else {
            return DoctorCheck(.fail, label, detail: "missing \(path)")
        }

        do {
            let result = try runner.run("/usr/bin/plutil", arguments: ["-lint", path], environment: [:])
            if result.succeeded {
                return DoctorCheck(.pass, label, detail: path)
            }
            return DoctorCheck(.fail, label, detail: commandDetail(result))
        } catch {
            return DoctorCheck(.fail, label, detail: error.localizedDescription)
        }
    }

    private func launchctlCheck(domain: String, label: String, displayName: String) -> DoctorCheck {
        do {
            let result = try runner.run("/bin/launchctl", arguments: ["print", "\(domain)/\(label)"], environment: [:])
            guard result.succeeded else {
                return DoctorCheck(.fail, "\(displayName) is loaded", detail: commandDetail(result))
            }

            if let status = TextParsers.launchctlLastExitStatus(from: result.stdout) {
                if status == 0 {
                    return DoctorCheck(.pass, "\(displayName) last exit status is 0")
                }
                return DoctorCheck(.fail, "\(displayName) last exit status is \(status)")
            }

            return DoctorCheck(.pass, "\(displayName) is loaded")
        } catch {
            return DoctorCheck(.fail, "\(displayName) is loaded", detail: error.localizedDescription)
        }
    }

    private func attachedImages() throws -> [DiskImageAttachment] {
        try MountStateFactory.matching(runner).attachments()
    }

    private static func unlistableImagesCheck(_ error: Error) -> DoctorCheck {
        DoctorCheck(
            .fail,
            "Attached disk images are listable",
            detail: (error as? CommandError)?.message ?? error.localizedDescription
        )
    }

    private func commandDetail(_ result: ProcessResult) -> String {
        [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private func simctlCheck(profiles: [String], arguments: [String], label: String) -> DoctorCheck {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let environment = ["PATH": "\(NSHomeDirectory())/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\(path)"]

        do {
            let result = try runner.run("/usr/bin/xcrun", arguments: ["simctl"] + profiles + arguments, environment: environment)
            if result.succeeded {
                if arguments == ["list", "runtimes"],
                   !result.stdout.contains("com.apple.CoreSimulator.SimRuntime") {
                    // Nothing is wrong with the storage. Many people build only for the Mac.
                    return DoctorCheck(.warn, "No simulator runtime is installed", detail: "simulators need one: Xcode > Settings > Components")
                }
                return DoctorCheck(.pass, label)
            }

            let detail = [result.stderr, result.stdout].filter { !$0.isEmpty }.joined(separator: "\n")
            return DoctorCheck(.fail, label, detail: detail.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return DoctorCheck(.fail, label, detail: error.localizedDescription)
        }
    }
}
