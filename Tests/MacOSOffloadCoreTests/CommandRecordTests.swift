import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }

/// The built tool in a temporary home, with a disk that is a folder. The agent is never loaded.
private struct Lab {
    let tool: String
    let config: StorageConfig

    init(_ ids: [String]) throws {
        tool = try #require(builtTool())
        config = StorageConfig(root: try engineTemporaryDirectory() + "/My SSD", home: try engineTemporaryDirectory())
        for id in ids { try write("x", "\(config.root)/Tools/\(id)/file") }
        // A small reserve, so that no test allocates 2 GB.
        try write("0", config.spaceReservePath)
        let uuid = try MountActions().detectVolume(of: config.root).uuid
        let saved = MountConfiguration(rootPath: config.root, volumeUUID: uuid, components: ids)
        try MountLifecycleFiles.write(configuration: saved, config: config, fileManager: fm)
    }

    func write(_ text: String, _ path: String) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Without a terminal on the input. `answer` starts it in one and types that.
    func run(_ arguments: [String], answer: String? = nil, home: Bool = true) throws -> (code: Int32, out: String, err: String) {
        let cleans = arguments.starts(with: ["tools", "clean"])
        if cleans { toolsByName.lock() }
        defer { if cleans { toolsByName.unlock() } }
        let process = Process(), out = Pipe(), err = Pipe(), input = Pipe()
        let command = [tool] + arguments + (home ? ["--home", config.home] : [])
        process.executableURL = URL(fileURLWithPath: answer == nil ? tool : "/usr/bin/script")
        process.arguments = answer == nil ? Array(command.dropFirst()) : ["-q", "/dev/null"] + command
        var environment = ProcessInfo.processInfo.environment
        environment["MACOS_OFFLOAD_ROOT"] = nil
        process.environment = environment
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        try process.run()
        if let answer { input.fileHandleForWriting.write(Data((answer + "\n").utf8)) } else { input.fileHandleForWriting.closeFile() }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errors = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text, errors)
    }

    var logPath: String { config.home + "/Library/Logs/macos-offload.log" }

    func log() throws -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: logPath, encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], "\(line)")
        }
    }
}

private extension Lab {
    func ends() throws -> [[String: Any]] { try log().filter { $0["event"] as? String == "end" } }
}

// MARK: - tools clean

@Test func cleaningWithoutATerminalNeedsYes() throws {
    let lab = try Lab(["pip"])
    let cache = lab.config.home + "/Library/Caches/pip/file"
    try lab.write(String(repeating: "x", count: 2_000_000), cache)
    let refused = try lab.run(["tools", "clean"])
    #expect(refused.code == 64 && refused.err.contains("--yes") && refused.err.contains("--dry-run"), "\(refused)")
    #expect(fm.fileExists(atPath: cache))
    let preview = try lab.run(["tools", "clean", "--dry-run"])
    #expect(preview.code == 0 && preview.out.contains("Delete the old pip cache") && fm.fileExists(atPath: cache), "\(preview)")
    let done = try lab.run(["tools", "clean", "--yes"])
    #expect(done.code == 0 && done.out.contains("Deleted the old pip cache") && !fm.fileExists(atPath: cache), "\(done)")
}

@Test func cleaningInATerminalAsksOnce() throws {
    let lab = try Lab(["pip"])
    let cache = lab.config.home + "/Library/Caches/pip/file"
    try lab.write(String(repeating: "x", count: 2_000_000), cache)
    for answer in ["", "n"] {
        let kept = try lab.run(["tools", "clean"], answer: answer)
        #expect(kept.out.contains("pip cache at ") && kept.out.contains("(2 MB)") && kept.out.contains("[y/N]"), "\(kept)")
        #expect(kept.out.contains("Nothing was deleted") && fm.fileExists(atPath: cache), "\(kept)")
    }
    let gone = try lab.run(["tools", "clean"], answer: "y")
    #expect(gone.out.components(separatedBy: "[y/N]").count == 2 && !fm.fileExists(atPath: cache), "\(gone)")
    // With nothing to delete there is no question.
    let empty = try lab.run(["tools", "clean"], answer: "y")
    #expect(empty.out.contains("No old caches to delete") && !empty.out.contains("[y/N]"), "\(empty)")
}

/// A cache that appears while the question is open was not on the list.
@Test func onlyWhatWasShownIsDeleted() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: ["pip", "go"]))
    func write(_ path: String) throws {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2_000_000).write(to: URL(fileURLWithPath: path + "/file"))
    }
    let pip = world.config.home + "/Library/Caches/pip", go = world.config.home + "/go/pkg/mod"
    try write(pip)
    let lines = try world.actions.cleanToolCaches(config: world.config, dryRun: false) { shown in
        #expect(shown.first?.contains(pip) == true && !shown.contains { $0.contains(go) })
        try? write(go)
        return true
    }
    #expect(lines.count == 1 && !fm.fileExists(atPath: pip) && fm.fileExists(atPath: go + "/file"))
}

// MARK: - what an uninstall leaves

@Test func uninstallEndsWithWhatStaysOnTheSSD() throws {
    let lab = try Lab(["pip", "go"])
    try lab.write("backup", lab.config.mountUserBackupRoot + "/1/archives/file")
    let result = try lab.run(["mounts", "uninstall", "--root", lab.config.root])
    #expect(result.code == 0, "\(result)")
    let lines = result.out.split(separator: "\n").map(String.init)
    let start = try #require(lines.firstIndex { $0.hasPrefix("Your files are still on the SSD") }, "\(result)")
    #expect(!lines[start...].contains { $0.hasPrefix("==>") }, "it is the end of the output")
    let end = lines[start...].joined(separator: "\n")
    for path in ["/Tools/pip", "/Tools/go", "/Xcode/UserBackups/mounts", "/Xcode/.macos-offload-reserve"] {
        #expect(end.contains(lab.config.root + path), "\(path) in \(end)")
    }
    #expect(fm.fileExists(atPath: lab.config.root + "/Tools/pip/file"))

    // The printed commands work, also without a saved disk.
    func command(_ marker: String) throws -> [String] {
        let line = try #require(lines[start...].first { $0.contains(marker) }, "\(marker)")
        let text = String(line[try #require(line.range(of: "macos-offload ")).upperBound...])
        let shell = try SystemCommandRunner().run("/bin/sh", arguments: ["-c", "printf '%s\\n' " + text], environment: [:])
        // Everything as printed, except that a test never starts the agent.
        return shell.stdout.split(separator: "\n").map(String.init).filter { $0 != "--load" }
    }
    let release = try lab.run(command("mounts reserve --release"), home: false)
    #expect(!fm.fileExists(atPath: lab.config.spaceReservePath), "\(release)")
    try lab.write("0", lab.config.spaceReservePath)
    let again = try lab.run(command("mounts install"), home: false)
    #expect(again.code == 0, "\(again)")
    #expect(try MountLifecycleFiles.loadConfiguration(config: lab.config, fileManager: fm)?.components?.sorted() == ["go", "pip"])
}

@Test func theListAfterAnUninstallCoversImagesAdoptedFoldersAndAnAbsentDisk() throws {
    let world = try ComponentWorld()
    let root = world.config.root
    _ = try world.install(ComponentRequest(profile: .yolo, only: ["archives", "colima", "npm", "pip"]))
    for path in [world.config.mountArchivesImage + "/bands", root + "/Mine/npm/file", root + "/Xcode/Xcode.app/Contents"] {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    _ = try world.actions.transferTool("npm", action: "adopt", path: root + "/Mine/npm", config: world.config, dryRun: false)
    let lines = world.actions.leftAfterUninstall(config: world.config)
    #expect(lines.contains { $0.contains("Xcode Archives (archives)") && $0.contains(world.config.mountArchivesImage) }, "\(lines)")
    #expect(!lines.contains { $0.contains("(colima)") || $0.contains("(pip)") }, "an empty folder is no loss: \(lines)")
    #expect(lines.contains { $0.contains(root + "/Xcode/Xcode.app") })
    #expect(lines.contains { $0.contains("mounts install --profile yolo --only archives,npm --load --root") }, "\(lines)")
    #expect(lines.contains { $0.contains("tools adopt npm") && $0.contains(root + "/Mine/npm") })
    let back = try #require(lines.first { $0.contains("mounts restore") })
    #expect(back.contains("--only archives ") && !back.contains("npm"))

    try fm.moveItem(atPath: root, toPath: root + "-away")
    let away = world.actions.leftAfterUninstall(config: world.config)
    #expect(away.first?.contains("not connected") == true && away.contains { $0.contains(root) }, "\(away)")
    #expect(try MountActions().leftAfterUninstall(config: StorageConfig(root: root, home: engineTemporaryDirectory())).isEmpty)
}

// MARK: - the operation log

@Test func everyChangeIsLoggedInTheHomeItWorksOn() throws {
    let lab = try Lab(["pip"])
    let real = NSHomeDirectory() + "/Library/Logs/macos-offload.log"
    let before = try StorageTransfer.info(real)?.st_size
    try lab.write(String(repeating: "x", count: 2_000_000), lab.config.home + "/Library/Caches/pip/file")
    for command in [["tools", "clean", "--dry-run"], ["mounts", "status"], ["doctor", "--skip-simctl"], ["components"], ["tools", "clean"],
                    ["mounts", "install", "--nonsense"], ["mounts", "uninstall", "--dry-run", "--root", lab.config.root], ["mounts", "install", "--help"]] {
        _ = try lab.run(command)
    }
    #expect(try lab.log().isEmpty, "nothing changed yet")

    _ = try lab.run(["mounts", "install", "--only", "go", "--root", lab.config.root])
    _ = try lab.run(["tools", "clean", "--yes"])
    _ = try lab.run(["mounts", "uninstall", "--root=" + lab.config.root])
    let log = try lab.ends()
    #expect(log.compactMap { $0["command"] as? String } == ["mounts install --only go --root '\(lab.config.root)'", "tools clean --yes", "mounts uninstall --root '\(lab.config.root)'"])
    #expect(log.allSatisfy { $0["version"] as? String == Version.current.version && $0["exitCode"] as? Int == 0 })
    let time = try #require(log.first?["time"] as? String)
    #expect(abs(try Date(time, strategy: .iso8601).timeIntervalSinceNow) < 600)
    #expect(log[0]["components"] as? [String] == ["go"])
    #expect((log[1]["actions"] as? [String])?.contains { $0.contains("Deleted the old pip cache") } == true)
    #expect(Set(log[2]["components"] as? [String] ?? []) == ["pip", "go"])
    #expect(try StorageTransfer.info(lab.logPath)!.st_mode & 0o777 == 0o600)
    #expect(try StorageTransfer.info(real)?.st_size == before, "the real home is not touched")
}

@Test func aFailureAndABackupAreInTheLog() throws {
    let lab = try Lab(["pip"])
    let failed = try lab.run(["mounts", "uninstall", "--root", "/Volumes/another-disk-\(UUID().uuidString)"])
    #expect(failed.code != 0)
    let entry = try #require(try lab.ends().first)
    #expect(entry["exitCode"] as? Int == Int(failed.code) && (entry["error"] as? String)?.contains("root mismatch") == true, "\(entry)")

    let log = OperationLog(arguments: ["mounts", "repair", "--migrate"], defaultHome: lab.config.home)
    log?.record(["Verify backup of archives at /Volumes/My SSD/Xcode/UserBackups/mounts/A/archives", "Mount x"])
    log?.finish(exitCode: 0)
    #expect(try lab.log().last?["backups"] as? [String] == ["/Volumes/My SSD/Xcode/UserBackups/mounts/A/archives"])
}

@Test func onlyChangingCommandsGetALogAndNoSecretsDo() throws {
    let home = try engineTemporaryDirectory()
    func log(_ words: String) -> OperationLog? { OperationLog(arguments: words.split(separator: " ").map(String.init), defaultHome: home) }
    for words in ["setup --yes", "repair", "eject", "init", "mount devices", "unmount devices", "install-shims", "install-launchd", "uninstall-launchd",
                  "mounts install", "mounts repair", "mounts uninstall", "mounts restore", "mounts recover", "mounts eject", "mounts compact",
                  "mounts reserve --release", "mounts reserve --restore", "mounts verify --mode e2e", "tools clean", "tools adopt npm /x", "tools import npm /x", "tools export npm /x",
                  "xcodes install 26", "xcodes adopt /x", "xcodes runtime-download 26", "xcodes runtime-import /x", "xcodes install-profile",
                  "xcodes uninstall-profile", "xcodes env install", "sim recreate --name x", "sim reset --name x"] {
        #expect(log(words) != nil, "\(words)")
        #expect(log(words + " --dry-run") == nil, "\(words)")
        #expect(log(words + " --help") == nil, "\(words)")
    }
    for words in ["", "help", "version", "doctor", "components", "mounts status", "mounts flush", "mounts reserve", "mounts agent", "mounts help", "mounts verify",
                  "tools env", "tools run uv -- uv publish --token secret", "xcodes run Xcode.app -- xcodebuild", "xcodes doctor", "sim devices", "wrap-xcrun simctl", "nonsense"] {
        #expect(log(words) == nil, "\(words)")
    }
    // An option that this tool does not have can be anything, so neither it nor its value is kept.
    let odd = try #require(log("mounts install --only archives --token secret1 --password=secret2 secret3"))
    odd.finish(exitCode: 78, error: "no")
    let text = try String(contentsOfFile: home + "/Library/Logs/macos-offload.log", encoding: .utf8)
    #expect(text.contains("--only archives") && !text.contains("secret") && !text.contains("token"), "\(text)")
    // The output of other programs is not ours to keep.
    let xcodes = try #require(log("xcodes install 26"))
    xcodes.finish(exitCode: 1, error: "xcodes said: secret4")
    #expect(try !String(contentsOfFile: home + "/Library/Logs/macos-offload.log", encoding: .utf8).contains("secret"))
}

@Test func theLogHasALimitAndNeverStopsACommand() throws {
    let lab = try Lab(["pip"])
    try lab.write(String(repeating: "x", count: OperationLog.limit) + "\n", lab.logPath)
    _ = try lab.run(["install-shims"])
    #expect(try StorageTransfer.info(lab.logPath)!.st_size < 100_000 && lab.ends().count == 1)
    #expect(try StorageTransfer.info(lab.logPath + ".1")!.st_size > OperationLog.limit)

    // A link is not followed, and a folder that cannot be written is no failure.
    let target = lab.config.home + "/target"
    try lab.write("mine", target)
    try fm.removeItem(atPath: lab.logPath)
    try fm.createSymbolicLink(atPath: lab.logPath, withDestinationPath: target)
    #expect(try lab.run(["install-shims"]).code == 0)
    #expect(try String(contentsOfFile: target, encoding: .utf8) == "mine")
    try fm.removeItem(atPath: lab.config.home + "/Library/Logs")
    try lab.write("a file", lab.config.home + "/Library/Logs")
    let result = try lab.run(["install-shims"])
    #expect(result.code == 0 && result.err.isEmpty, "\(result)")
    // No home, no log. It is not created for this.
    let missing = lab.config.home + "/missing"
    OperationLog(arguments: ["eject"], defaultHome: missing)?.finish(exitCode: 0)
    #expect(!fm.fileExists(atPath: missing))
}

/// Waits until the log has a line that fits. The command can need a moment to start.
private func wait(_ lab: Lab, _ fits: ([String: Any]) -> Bool) throws -> [String: Any]? {
    let end = Date().addingTimeInterval(20)
    while Date() < end {
        if let line = try lab.log().first(where: fits) { return line }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return nil
}

/// The command waits for the lock, which every change needs, so it is stopped at a known place.
@Test func aStoppedCommandLeavesItsStartInTheLog() throws {
    for signal in [SIGINT, SIGKILL] {
        let lab = try Lab(["pip"])
        try fm.createDirectory(atPath: lab.config.applicationSupportDirectory, withIntermediateDirectories: true)
        let lock = open(lab.config.mountLockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(lock >= 0 && flock(lock, LOCK_EX) == 0)
        defer { close(lock) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lab.tool)
        process.arguments = ["mounts", "install", "--only", "go", "--root", lab.config.root, "--home", lab.config.home]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let start = try wait(lab) { $0["event"] as? String == "start" }
        kill(process.processIdentifier, signal)
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
        let line = try #require(start, "no start line")
        #expect((line["command"] as? String)?.hasPrefix("mounts install --only go") == true && line["components"] as? [String] == ["go"])
        #expect(line["id"] as? String != nil && line["result"] == nil && line["exitCode"] == nil)
        #expect(try lab.log().count == 1, "no end line")

        #expect(flock(lock, LOCK_UN) == 0)
        _ = try lab.run(["mounts", "install", "--only", "go", "--root", lab.config.root])
        let log = try lab.log()
        try #require(log.count == 3)
        #expect(log[1]["event"] as? String == "start" && log[2]["event"] as? String == "end")
        #expect(log[1]["id"] as? String == log[2]["id"] as? String && log[1]["id"] as? String != line["id"] as? String)
    }
}

/// A real copy in temporary folders, stopped while it writes the backup. The agent is never loaded.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func aStoppedCopyIsInTheLogBeforeItsRecovery() throws {
    let lab = try Lab(["pip"])
    let folder = lab.config.mountArchivesMount
    try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
    for name in 0..<3000 { try Data(repeating: 1, count: 100_000).write(to: URL(fileURLWithPath: folder + "/\(name)")) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: lab.tool)
    process.arguments = ["mounts", "install", "--only", "archives", "--migrate", "--root", lab.config.root, "--home", lab.config.home]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    let end = Date().addingTimeInterval(30)
    while process.isRunning, Date() < end,
          (try? fm.subpathsOfDirectory(atPath: lab.config.mountUserBackupRoot))?.contains(where: { $0.contains("/archives/") }) != true { usleep(1_000) }
    kill(process.processIdentifier, SIGINT)
    process.waitUntilExit()
    #expect(process.terminationReason == .uncaughtSignal && fm.fileExists(atPath: MountOperation.path(lab.config)))
    let recovered = try lab.run(["mounts", "recover", "--root", lab.config.root])
    #expect(recovered.code == 0, "\(recovered)")
    let log = try lab.log()
    #expect(log.map { $0["event"] as? String } == ["start", "start", "end"])
    #expect((log.first?["command"] as? String)?.contains("--only archives --migrate") == true)
    #expect((log.last?["backups"] as? [String])?.first?.hasSuffix("/archives") == true, "\(log)")
    #expect(try StorageTransfer.entries(folder).count == 3000)
}

@Test func everyStartedCommandHasAnEnd() throws {
    let lab = try Lab(["pip"])
    try lab.write("mine", lab.config.mountArchivesMount + "/A.xcarchive")
    // Stops after its start, with the code that a wrong command line also has.
    let refused = try lab.run(["mounts", "install", "--only", "archives", "--root", lab.config.root])
    #expect(refused.code == 64 && refused.err.contains("Choose --migrate"), "\(refused)")
    try lab.write(String(repeating: "x", count: 2_000_000), lab.config.home + "/Library/Caches/pip/file")
    // A question that is answered with no starts nothing.
    _ = try lab.run(["tools", "clean"], answer: "n")
    _ = try lab.run(["tools", "clean"], answer: "y")
    let log = try lab.log()
    #expect(log.compactMap { $0["event"] as? String } == ["start", "end", "start", "end"], "\(log)")
    #expect(log.count == 4 && log[1]["exitCode"] as? Int == 64 && log[3]["exitCode"] as? Int == 0)
    #expect(Set(log.compactMap { $0["id"] as? String }).count == 2)
}

/// Setup changes nothing before its last question.
@Test func setupIsLoggedFromItsStart() throws {
    let lab = try Lab(["pip"])
    let done = try lab.run(["setup", "--yes", "--no-load", "--no-shell", "--root", lab.config.root])
    #expect(done.code == 0, "\(done)")
    #expect(try lab.log().compactMap { $0["event"] as? String } == ["start", "end"])
    _ = try lab.run(["setup", "--yes", "--no-load", "--except", "nonsense", "--root", lab.config.root])
    #expect(try lab.log().count == 2, "a wrong name starts nothing")
}

// MARK: - what the SSD holds

@Test func onlyTheDetailedReportsMeasureTheSSD() throws {
    let lab = try Lab(["pip"])
    try lab.write(String(repeating: "x", count: 3_000_000), lab.config.mountArchivesImage + "/bands/0")
    try lab.write(String(repeating: "x", count: 5_000_000), lab.config.mountUserBackupRoot + "/1/archives/file")
    func check(_ text: String, _ place: Comment) {
        #expect(text.contains("Xcode Archives (archives)") && text.contains(" 3 MB"), place)
        #expect(text.contains("5 MB") && text.contains(lab.config.mountUserBackupRoot), place)
    }
    check(try lab.run(["mounts", "status", "--verbose", "--root", lab.config.root]).out, "status --verbose")
    check(try lab.run(["doctor", "--skip-simctl", "--root", lab.config.root]).out, "doctor")
    let fast = try lab.run(["mounts", "status", "--root", lab.config.root]).out
    #expect(!fast.contains("UserBackups") && !fast.contains("Xcode Archives (archives)"), "\(fast)")
    let left = try lab.run(["mounts", "uninstall", "--root", lab.config.root]).out
    #expect(left.contains("Backups of your folders (5 MB): \(lab.config.mountUserBackupRoot)"), "\(left)")
}
