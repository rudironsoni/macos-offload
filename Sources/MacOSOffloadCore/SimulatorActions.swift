import Foundation

public struct SimulatorActions {
    private let runner: CommandRunning
    private var simctl = ["simctl"]
    /// Throws when the simulators are on a disk that is not ready. simctl would print an empty list.
    private var requireDevices: () throws -> Void = {}
    /// Names the Xcode that has the simctl. Asked for every command, because the disk can go.
    private var developer: () throws -> [String: String] = { [:] }

    public static func installed(home: String, runner: CommandRunning = SystemCommandRunner()) throws -> SimulatorActions {
        try installed(home: home, runner: runner, environment: ProcessInfo.processInfo.environment, places: XcodePlaces())
    }

    static func installed(home: String, runner: CommandRunning, environment: [String: String], places: XcodePlaces) throws -> SimulatorActions {
        var actions = SimulatorActions(runner: runner)
        let lookup = StorageConfig(root: "/", home: home)
        let saved = try MountLifecycleFiles.loadConfiguration(config: lookup, fileManager: .default)
        let config = saved.map { lookup.replacingRoot($0.rootPath) } ?? lookup
        actions.developer = {
            guard let folder = LocalXcode.developerFolder(config: config, runner: runner, environment: environment, places: places) else {
                throw LocalXcode.notFound
            }
            return ["DEVELOPER_DIR": folder]
        }
        guard let saved else { return actions }
        let ids = try Components.installedIDs(saved: saved)
        let mounts = MountActions(runner: runner)
        if ids.contains("devices") {
            actions.requireDevices = { try mounts.requireSimulators(config) }
        }
        guard ids.contains("runtime-image") else { return actions }
        let current = try mounts.resolvedConfig(config)
        let runtime = Components.mounts(ids: ["runtime-image"], config: current)
        _ = try mounts.verifiedMountedIDs(mounts: runtime)
        actions.simctl += runtime.profileArguments(current)
        return actions
    }

    public init(runner: CommandRunning = SystemCommandRunner()) {
        self.runner = runner
    }

    public func listRuntimes() throws -> String {
        try runSimctl(["list", "runtimes"])
    }

    public func listDevices(availableOnly: Bool) throws -> String {
        try requireDevices()
        var arguments = ["list", "devices"]
        if availableOnly {
            arguments.append("available")
        }
        return try runSimctl(arguments)
    }

    public func recreate(
        name: String,
        deviceType: String,
        runtime: String,
        boot: Bool,
        bootTimeoutSeconds: Int
    ) throws -> [String] {
        try reset(name: name, deviceType: deviceType, runtime: runtime, boot: boot, verify: false,
                  bootTimeoutSeconds: bootTimeoutSeconds, screenshotPath: nil)
    }

    public func reset(
        name: String,
        deviceType: String,
        runtime: String,
        boot: Bool,
        verify: Bool,
        bootTimeoutSeconds: Int,
        screenshotPath: String?
    ) throws -> [String] {
        struct Inventory: Decodable {
            struct Entry: Decodable { let name: String; let udid: UUID; let state: String }
            let devices: [String: [Entry]]
        }
        guard !name.isEmpty, !name.hasPrefix("-"), bootTimeoutSeconds > 0 else {
            throw CommandError("expected a simulator name and a positive boot timeout", exitCode: 64)
        }
        try requireDevices()
        let output = try runSimctl(["list","devices","-j"])
        let inventory = try JSONDecoder().decode(Inventory.self, from: Data(output.utf8))
        let devices = inventory.devices.values.flatMap { $0 }
        let matches = devices.filter { $0.name == name }
        guard matches.count <= 1 else {
            throw CommandError("multiple simulators named \(name.shellQuoted). Rename one before replacing.", exitCode: 65)
        }
        // simctl permits duplicate names. Only the original UDID is eligible for removal.
        let created = try runSimctl(["create", name, deviceType, runtime], timeout: 60)
        guard let id = UUID(uuidString: created.trimmingCharacters(in: .whitespacesAndNewlines)),
              !devices.contains(where: { $0.udid == id }) else {
            throw CommandError("simctl did not return a new device UUID. Inspect sim devices --all.", exitCode: 65)
        }
        let udid = id.uuidString
        var actions = ["xcrun simctl create \(name.shellQuoted) \(deviceType.shellQuoted) \(runtime.shellQuoted)"]
        do {
            if boot || verify {
                actions += try bootAndWait(udid: udid, bootTimeoutSeconds: bootTimeoutSeconds)
            }
            if verify {
                actions += try verifyResponsiveAndScreenshot(udid: udid, screenshotPath: screenshotPath,
                                                             timeoutSeconds: bootTimeoutSeconds)
            }
            if let original = matches.first {
                let old = original.udid.uuidString
                if original.state != "Shutdown" {
                    _ = try runSimctl(["shutdown", old], timeout: 60)
                    actions.append("xcrun simctl shutdown \(old)")
                }
                _ = try runSimctl(["delete", old], timeout: 60)
                actions.append("xcrun simctl delete \(old)")
            }
        } catch {
            let failure = error as? CommandError
            let previous = matches.first.map { ", original \($0.udid.uuidString)" } ?? ""
            throw CommandError("\(failure?.message ?? error.localizedDescription). Inspect new device \(udid)\(previous) with sim devices --all.",
                               exitCode: failure?.exitCode ?? 70)
        }
        return actions
    }

    public func verify(
        name: String?,
        udid explicitUDID: String?,
        bootTimeoutSeconds: Int,
        screenshotPath: String?
    ) throws -> [String] {
        let device = try resolveDevice(name: name, udid: explicitUDID)
        var actions = try bootAndWait(udid: device.udid, bootTimeoutSeconds: bootTimeoutSeconds)
        actions.append(
            contentsOf: try verifyResponsiveAndScreenshot(
                udid: device.udid,
                screenshotPath: screenshotPath,
                timeoutSeconds: bootTimeoutSeconds
            )
        )

        return actions
    }

    private func verifyResponsiveAndScreenshot(
        udid: String,
        screenshotPath: String?,
        timeoutSeconds: Int
    ) throws -> [String] {
        var actions: [String] = []

        let spawnResult = try xcrun(["spawn", udid, "/bin/echo", "responsive"], timeout: TimeInterval(timeoutSeconds))
        guard spawnResult.succeeded else {
            throw CommandError(nonEmptyOutput(from: spawnResult), exitCode: spawnResult.exitCode)
        }
        let spawnOutput = spawnResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spawnOutput == "responsive" else {
            throw CommandError("simulator did not return responsive marker", exitCode: 65)
        }
        actions.append("xcrun simctl spawn \(udid.shellQuoted) /bin/echo responsive")

        let screenshot = screenshotPath ?? "\(NSTemporaryDirectory())macos-offload-\(udid)-screenshot.png"
        let screenshotResult = try xcrun(["io", udid, "screenshot", screenshot], timeout: TimeInterval(timeoutSeconds))
        guard screenshotResult.succeeded else {
            throw CommandError(nonEmptyOutput(from: screenshotResult), exitCode: screenshotResult.exitCode)
        }
        actions.append("xcrun simctl io \(udid.shellQuoted) screenshot \(screenshot.shellQuoted)")

        return actions
    }

    public func open(
        name: String?,
        udid explicitUDID: String?,
        bootTimeoutSeconds: Int
    ) throws -> [String] {
        guard name != nil || explicitUDID != nil else {
            throw CommandError("missing required option: --name or --udid", exitCode: 64)
        }
        guard !(name != nil && explicitUDID != nil) else {
            throw CommandError("pass either --name or --udid, not both", exitCode: 64)
        }

        var actions: [String] = []
        let device = try resolveDevice(name: name, udid: explicitUDID)
        let isKnownBooted = device.state.localizedCaseInsensitiveCompare("Booted") == .orderedSame

        if isKnownBooted {
            actions.append("xcrun simctl boot \(device.udid.shellQuoted) # already booted")
        } else {
            actions.append(contentsOf: try bootAndWait(udid: device.udid, bootTimeoutSeconds: bootTimeoutSeconds))
        }

        if isKnownBooted {
            let bootStatus = try xcrun(["bootstatus", device.udid, "-b"], environment: ["SIMCTL_CHILD_BOOTSTATUS_TIMEOUT": "\(bootTimeoutSeconds)"],
                                       timeout: TimeInterval(bootTimeoutSeconds))
            guard bootStatus.succeeded else {
                throw CommandError(nonEmptyOutput(from: bootStatus), exitCode: bootStatus.exitCode)
            }
            actions.append("xcrun simctl bootstatus \(device.udid.shellQuoted) -b")
        }

        let openResult = try runner.run(
            "/usr/bin/open",
            arguments: ["-a", "Simulator", "--args", "-CurrentDeviceUDID", device.udid],
            environment: [:],
            timeoutSeconds: 30
        )
        guard openResult.succeeded else {
            throw CommandError(nonEmptyOutput(from: openResult), exitCode: openResult.exitCode)
        }
        actions.append("open -a Simulator --args -CurrentDeviceUDID \(device.udid.shellQuoted)")

        let activateResult = try runner.run(
            "/usr/bin/osascript",
            arguments: ["-e", "tell application \"Simulator\" to activate"],
            environment: [:],
            timeoutSeconds: 30
        )
        guard activateResult.succeeded else {
            throw CommandError(nonEmptyOutput(from: activateResult), exitCode: activateResult.exitCode)
        }
        actions.append("osascript -e 'tell application \"Simulator\" to activate'")

        return actions
    }

    private func bootAndWait(udid: String, bootTimeoutSeconds: Int) throws -> [String] {
        var actions: [String] = []
        let bootResult = try xcrun(["boot", udid], timeout: TimeInterval(bootTimeoutSeconds))
        if !bootResult.succeeded && !isAlreadyBooted(bootResult) {
            throw CommandError(nonEmptyOutput(from: bootResult), exitCode: bootResult.exitCode)
        }
        actions.append("xcrun simctl boot \(udid.shellQuoted)")

        let bootStatus = try xcrun(["bootstatus", udid, "-b"], environment: ["SIMCTL_CHILD_BOOTSTATUS_TIMEOUT": "\(bootTimeoutSeconds)"],
                                   timeout: TimeInterval(bootTimeoutSeconds))
        guard bootStatus.succeeded else {
            throw CommandError(nonEmptyOutput(from: bootStatus), exitCode: bootStatus.exitCode)
        }
        actions.append("xcrun simctl bootstatus \(udid.shellQuoted) -b")
        return actions
    }

    private func xcrun(_ arguments: [String], environment: [String: String] = [:], timeout: TimeInterval) throws -> ProcessResult {
        let environment = try environment.merging(developer()) { $1 }
        return try runner.run("/usr/bin/xcrun", arguments: simctl + arguments, environment: environment, timeoutSeconds: timeout)
    }

    private func runSimctl(_ arguments: [String], timeout: TimeInterval = 30) throws -> String {
        let result = try xcrun(arguments, timeout: timeout)
        guard result.succeeded else {
            throw CommandError(nonEmptyOutput(from: result), exitCode: result.exitCode)
        }
        return result.stdout
    }

    private func resolveDevice(name: String?, udid explicitUDID: String?) throws -> SimulatorDevice {
        try requireDevices()
        if let explicitUDID {
            return SimulatorDevice(name: explicitUDID, udid: explicitUDID, state: "")
        }

        guard let name else {
            throw CommandError("missing required option: --name or --udid", exitCode: 64)
        }

        let devicesOutput = try runSimctl(["list", "devices", "available"])
        let matches = parseDevices(devicesOutput).filter { $0.name == name }
        guard !matches.isEmpty else {
            throw CommandError("simulator not found: \(name)", exitCode: 66)
        }

        if matches.count == 1 {
            return matches[0]
        }

        let bootedMatches = matches.filter { $0.state.localizedCaseInsensitiveCompare("Booted") == .orderedSame }
        if bootedMatches.count == 1 {
            return bootedMatches[0]
        }

        let choices = matches
            .map { "  \($0.name) (\($0.udid)) (\($0.state))" }
            .joined(separator: "\n")
        throw CommandError("multiple simulators named \(name.shellQuoted). Pass --udid.\n\(choices)", exitCode: 65)
    }

    private func parseDevices(_ output: String) -> [SimulatorDevice] {
        output
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { parseDeviceLine(String($0)) }
    }

    private func parseDeviceLine(_ line: String) -> SimulatorDevice? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("=="),
              !trimmed.hasPrefix("--"),
              trimmed.hasSuffix(")") else {
            return nil
        }

        guard let stateStart = trimmed.range(of: " (", options: .backwards) else {
            return nil
        }
        let stateWithClosingParen = trimmed[stateStart.upperBound...]
        let state = String(stateWithClosingParen.dropLast())

        let beforeState = String(trimmed[..<stateStart.lowerBound])
        guard let udidStart = beforeState.range(of: " (", options: .backwards),
              beforeState.hasSuffix(")") else {
            return nil
        }

        let udidWithClosingParen = beforeState[udidStart.upperBound...]
        let udid = String(udidWithClosingParen.dropLast())
        let name = String(beforeState[..<udidStart.lowerBound])
        guard !name.isEmpty, !udid.isEmpty, !state.isEmpty else {
            return nil
        }

        return SimulatorDevice(name: name, udid: udid, state: state)
    }

    private func isAlreadyBooted(_ result: ProcessResult) -> Bool {
        let output = "\(result.stderr)\n\(result.stdout)"
        return output.localizedCaseInsensitiveContains("current state: Booted")
            || output.localizedCaseInsensitiveContains("device already booted")
    }

    private func nonEmptyOutput(from result: ProcessResult) -> String {
        let output = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard output.range(of: #"\bCode=513\b|stuck in creation"#, options: .regularExpression) != nil else {
            return output.isEmpty ? "simctl command failed" : output
        }
        // The service that writes the simulators is a program of its own for macOS.
        return output + "\nmacOS privacy probably keeps the simulator service from the SSD. Open System Settings > Privacy & Security, "
            + "allow your terminal and macos-offload under Files & Folders or Full Disk Access, restart the Mac and try again"
    }
}

private extension MountActions {
    func requireSimulators(_ config: StorageConfig) throws {
        do {
            let mounts = Components.mounts(ids: ["devices"], config: try quickConfig(config))
            _ = try verifiedMountedIDs(mounts: mounts)
            guard let mount = mounts.first, !probe.isDead(mountPoint: mount.mountPoint) else {
                throw CommandError("the simulator storage does not answer", exitCode: 69)
            }
        } catch let error as CommandError where error.exitCode == 69 {
            throw CommandError("""
            the simulators are stored on the external disk, and it is not ready.
            Reason: \(error.message)
            Connect the disk and run the command again. If it is connected: macos-offload mounts repair
            """, exitCode: 69)
        }
    }
}

private struct SimulatorDevice {
    let name: String
    let udid: String
    let state: String
}
