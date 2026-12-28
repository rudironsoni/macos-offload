import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }

private func write(_ text: String, to path: String, mode: Int = 0o644) throws {
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

/// The world of an install, with the settings of its user.
private func install(_ world: ComponentWorld, _ request: ComponentRequest, _ settings: [String: String] = [:], home: String? = nil,
                     dryRun: Bool = false) throws -> [String] {
    var actions = world.actions
    actions.environment = settings.merging(["HOME": home ?? world.config.home]) { $1 }
    return try actions.install(config: world.config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: dryRun, components: request)
}

private let everything = ComponentRequest(profile: .yolo, except: ["runtimes"])
private func only(_ id: String) -> ComponentRequest { ComponentRequest(profile: .yolo, only: [id]) }

// MARK: - a tool that uses another folder

/// Colima ignores its other folders as soon as ~/.colima exists.
@Test(arguments: ["COLIMA_HOME", "XDG_CONFIG_HOME", "~/.config/colima"])
func anInstallNeverHidesTheVirtualMachinesOfColima(place: String) throws {
    let world = try ComponentWorld()
    let home = world.config.home, elsewhere = try engineTemporaryDirectory()
    var settings: [String: String] = [:]
    if place == "~/.config/colima" { try write("vm", to: home + "/.config/colima/default/colima.yaml") } else { settings[place] = elsewhere }

    let named = #expect(throws: CommandError.self) { try install(world, only("colima"), settings) }
    #expect(named?.exitCode == 78 && named?.message.contains("hide your virtual machines") == true, "\(String(describing: named))")
    #expect(named?.message.contains(place.replacingOccurrences(of: "~", with: home)) == true)
    #expect(world.saved() == nil && !fm.fileExists(atPath: home + "/.colima"))

    for dryRun in [true, false] {
        let lines = try install(world, everything, settings, dryRun: dryRun).filter { $0.contains("colima") }
        #expect(lines.count == 1 && lines.first?.hasPrefix("Skip colima: ") == true, "\(lines)")
    }
    #expect(world.saved()?.components?.contains("colima") == false && world.attached.contains("ollama"))
    #expect(!fm.fileExists(atPath: home + "/.colima"))
}

@Test func colimaMovesWhenItUsesItsUsualFolder() throws {
    // ~/.colima exists, so Colima ignores the others.
    let world = try ComponentWorld()
    try fm.createDirectory(atPath: world.config.home + "/.colima", withIntermediateDirectories: true)
    try write("old", to: world.config.home + "/.config/colima/default/colima.yaml")
    let lines = try install(world, only("colima"), ["XDG_CONFIG_HOME": "/elsewhere", "COLIMA_HOME": "/missing"])
    #expect(world.attached == ["colima"] && !lines.contains { $0.hasPrefix("Warning: ") }, "\(lines)")
    // Colima ignores a COLIMA_HOME that is not there.
    let other = try ComponentWorld()
    _ = try install(other, only("colima"), ["COLIMA_HOME": "/missing"])
    #expect(other.attached == ["colima"])
}

@Test(arguments: [
    ("rustup", "RUSTUP_HOME", ""), ("nvm", "NVM_DIR", ""), ("mise", "MISE_DATA_DIR", ""), ("mise", "XDG_DATA_HOME", "/mise"),
    ("uv-python", "UV_PYTHON_INSTALL_DIR", ""), ("uv-python", "XDG_DATA_HOME", "/uv/python"), ("android-sdk", "ANDROID_HOME", ""),
    ("android-avd", "ANDROID_AVD_HOME", ""), ("android-avd", "ANDROID_USER_HOME", "/avd"), ("huggingface", "HF_HOME", "/hub"),
    ("huggingface", "XDG_CACHE_HOME", "/huggingface/hub"), ("ollama", "OLLAMA_MODELS", ""), ("playwright", "PLAYWRIGHT_BROWSERS_PATH", ""),
    ("pnpm", "PNPM_HOME", "/store"), ("pnpm", "XDG_DATA_HOME", "/pnpm/store")
])
func aToolWithAnotherFolderIsNamed(id: String, variable: String, ending: String) throws {
    let world = try ComponentWorld()
    let path = try #require(Components.mounts(ids: [id], config: world.config).first?.mountPoint)
    // By name it is installed, with one line about it.
    let lines = try install(world, only(id), [variable: "/elsewhere"]).filter { $0.contains("/elsewhere") }
    #expect(lines.count == 1 && lines.first?.contains("remove that setting") == true && lines.first?.contains(variable) == true && lines.first?.contains(path) == true, "\(lines)")
    #expect(world.attached == [id])
    // An install that has it keeps it.
    _ = try install(world, .none, [variable: "/elsewhere"])
    #expect(world.saved()?.components == [id])

    // With a profile it stays out.
    let whole = try ComponentWorld()
    let notes = try install(whole, everything, [variable: "/elsewhere"])
    #expect(notes.contains { $0.hasPrefix("Skip \(id): ") && $0.contains(variable) }, "\(notes)")
    #expect(!whole.attached.contains(id) && whole.saved()?.components?.contains(id) == false && !fm.fileExists(atPath: path.replacingOccurrences(of: world.config.home, with: whole.config.home)))

    // The usual folder, written out, is no other folder.
    let same = try ComponentWorld()
    let usual = same.config.home + path.dropFirst(world.config.home.count)
    let silent = try install(same, only(id), [variable: String(usual.dropLast(ending.count)) + (ending.isEmpty ? "/" : "")])
    #expect(!silent.contains { $0.contains(variable) }, "\(silent)")
}

/// uv keeps its older folder as long as that exists.
@Test func anOlderFolderOfUvIsNoticed() throws {
    let world = try ComponentWorld()
    try fm.createDirectory(atPath: world.config.home + "/Library/Application Support/uv", withIntermediateDirectories: true)
    #expect(try install(world, everything).contains { $0.hasPrefix("Skip uv-python: ") && $0.contains("Application Support/uv") })
}

/// The variables of this shell say nothing about another home.
@Test func settingsOfAnotherHomeDoNotCount() throws {
    let world = try ComponentWorld()
    let lines = try install(world, everything, ["NVM_DIR": "/elsewhere"], home: "/Users/other")
    #expect(world.attached.contains("nvm") && !lines.contains { $0.contains("NVM_DIR") })
}

// MARK: - folders that the install made

@Test func anUninstallRemovesTheFolderThatTheInstallMade() throws {
    let world = try ComponentWorld()
    let colima = world.config.home + "/.colima", ollama = world.config.home + "/.ollama/models", nvm = world.config.home + "/.nvm"
    try fm.createDirectory(atPath: ollama, withIntermediateDirectories: true)
    _ = try install(world, ComponentRequest(profile: .yolo, only: ["colima", "ollama", "nvm"]))
    // Eject, unplug and the agent only lock the folders.
    world.detachAll()
    #expect(try enginePermissions(colima) == 0o555)
    _ = try world.actions.reconcile(config: world.config, dryRun: false)
    let lines = try world.actions.uninstall(components: ComponentRequest(only: ["colima"]), config: world.config, dryRun: false)
    #expect(!fm.fileExists(atPath: colima) && lines.contains { $0.contains("empty folder") && $0.contains(colima) }, "\(lines)")

    // A folder with anything in it stays, and so does one that was there before.
    world.detachAll()
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nvm)
    try write("mine", to: nvm + "/file")
    _ = try world.actions.uninstall(config: world.config, scope: .user, unload: false, dryRun: false)
    #expect(try String(contentsOfFile: nvm + "/file", encoding: .utf8) == "mine")
    #expect(try enginePermissions(ollama) == 0o755)
}

@Test func aFailedInstallRemovesTheFoldersThatItMade() throws {
    let world = try ComponentWorld()
    try fm.createDirectory(atPath: world.config.home + "/.nvm", withIntermediateDirectories: true)
    world.failAttach = ["colima"]
    #expect(throws: CommandError.self) { try install(world, ComponentRequest(profile: .yolo, only: ["colima", "mise", "nvm"])) }
    #expect(!fm.fileExists(atPath: world.config.home + "/.colima") && !fm.fileExists(atPath: world.config.home + "/.local/share/mise"))
    #expect(try enginePermissions(world.config.home + "/.nvm") == 0o755)
    #expect(world.attached.isEmpty && world.saved() == nil)
}

// MARK: - a linked ~/Library/Developer

/// 0.3.3 accepted it. The mount table shows the real path, and this version compares paths as
/// text, so that a dead mount can never make it hang.
@Test func aLinkedDeveloperFolderIsExplainedAndTheStepsWork() throws {
    let world = try ComponentWorld()
    let link = world.config.home + "/Library/Developer", target = try engineTemporaryDirectory() + "/My Developer"
    try fm.createDirectory(atPath: target + "/Xcode", withIntermediateDirectories: true)
    try write("kept", to: target + "/Xcode/file")
    try fm.createDirectory(atPath: world.config.home + "/Library", withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
    try world.writeSaved("{\"rootPath\":\"\(world.config.root)\",\"schemaVersion\":1,\"volumeUUID\":\"local:\(world.config.root)\"}")

    let agent = #expect(throws: CommandError.self) { try world.actions.reconcile(config: world.config, dryRun: false) }
    let repair = #expect(throws: CommandError.self) { try world.install() }
    let new = (link + ".new").shellQuoted
    let command = "mv \(target.shellQuoted) \(new) && rm \(link.shellQuoted) && mv \(new) \(link.shellQuoted)"
    let shown = world.status().checks.filter { $0.status == .fail }.compactMap(\.detail).joined(separator: "\n")
    for text in [agent?.message ?? "", repair?.message ?? "", world.snapshot()?.lastError ?? "", shown] {
        #expect(text.contains("\(link) is a link to \(target)") && text.contains("Restart") && text.contains(command)
            && text.contains("mounts repair --load"), "\(text)")
    }
    #expect(try fm.contentsOfDirectory(atPath: target) == ["Xcode"])
    #expect(world.attached.isEmpty)

    #expect(try SystemCommandRunner().run("/bin/sh", arguments: ["-c", command]).succeeded)
    _ = try world.install()
    #expect(world.attached.sorted() == ["archives", "derived-data", "devices"])
    #expect(try String(contentsOfFile: link + "/Xcode/file", encoding: .utf8) == "kept")
}

/// The steps copy the files to this Mac when they are on another disk, and that disk can be away.
@Test func aLinkedFolderOnAnotherDiskIsExplained() throws {
    func refusal(_ target: String) throws -> String {
        let home = try engineTemporaryDirectory()
        try fm.createDirectory(atPath: home + "/Library", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: home + "/Library/Developer", withDestinationPath: target)
        let error = #expect(throws: CommandError.self) { try Components.refuseLink(at: home + "/Library/Developer/Xcode/Archives", below: home) }
        return error?.message ?? ""
    }
    // /dev is another file system on every Mac.
    let other = try refusal("/dev"), away = try refusal("/Volumes/Gone/Developer"), same = try refusal(try engineTemporaryDirectory())
    #expect(other.contains("free space") && other.contains("ditto /dev "), "\(other)")
    #expect(away.contains("Connect its disk") && away.contains("/Volumes/Gone/Developer") && !away.contains("mv "), "\(away)")
    #expect(!same.contains("free space") && !same.contains("Connect its disk"), "\(same)")
}

/// A step that fails must not take the link away, or the files look lost.
@Test func theStepsForALinkKeepItWhenTheFilesDoNotMove() throws {
    let home = try engineTemporaryDirectory(), target = try engineTemporaryDirectory() + "/Dev"
    let link = home + "/Library/Developer"
    try write("kept", to: target + "/file")
    try fm.createDirectory(atPath: home + "/Library", withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
    let error = #expect(throws: CommandError.self) { try Components.refuseLink(at: link + "/Xcode", below: home) }
    let message = try #require(error?.message)
    let start = try #require(message.range(of: "run: ")), end = try #require(message.range(of: " 3. Run "))
    let command = String(message[start.upperBound..<end.lowerBound])
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home + "/Library")
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/Library") }
    #expect(try !SystemCommandRunner().run("/bin/sh", arguments: ["-c", command]).succeeded)
    #expect(try fm.destinationOfSymbolicLink(atPath: link) == target)
    #expect(try String(contentsOfFile: link + "/file", encoding: .utf8) == "kept")
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/Library")
    // The other way to fail: the target is in a folder that cannot give it away, like a volume root.
    let parent = (target as NSString).deletingLastPathComponent
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent) }
    #expect(try !SystemCommandRunner().run("/bin/sh", arguments: ["-c", command]).succeeded)
    #expect(try String(contentsOfFile: link + "/file", encoding: .utf8) == "kept")
}

/// Repair without a saved install would set up the default components.
@Test func aFirstInstallWithALinkSaysToRunTheSameCommandAgain() throws {
    let world = try ComponentWorld()
    let target = try engineTemporaryDirectory()
    try fm.createDirectory(atPath: world.config.home + "/Library", withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: world.config.home + "/Library/Developer", withDestinationPath: target)
    let error = #expect(throws: CommandError.self) { try world.install(ComponentRequest(only: ["derived-data"])) }
    let message = error?.message ?? ""
    #expect(message.contains("the same macos-offload command again") && !message.contains("mounts repair"), "\(message)")
}

/// The plan counts only what the install moves.
@Test func thePlanLeavesOutWhatTheInstallSkips() throws {
    let world = try ComponentWorld()
    var actions = world.actions
    actions.environment = ["HOME": world.config.home, "NVM_DIR": "/other"]
    try write("data", to: world.config.home + "/.nvm/file")
    let request = ComponentRequest(profile: .yolo)
    let lines = actions.installPlan(config: world.config, request: request, policy: .migrate).lines.joined(separator: "\n")
    #expect(lines.contains("Start empty on the SSD") && !lines.contains("nvm"), "\(lines)")
}

/// The files come back to a folder that the install made, and the empty one leaves.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACOS_OFFLOAD_DISK_TESTS"] == "1"))
func filesComeBackToAFolderThatTheInstallMade() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let actions = MountActions()
    defer {
        for mount in ManagedMounts.catalogue(config: config) where (try? actions.state.mounts().entry(at: mount.mountPoint)) != nil {
            _ = try? actions.unmount(managedMount: mount, dryRun: false)
        }
    }
    let ids = ComponentRequest(profile: .yolo, only: ["nvm", "ollama"])
    let nvm = config.home + "/.nvm", ollama = config.home + "/.ollama/models"
    func install() throws {
        _ = try actions.install(config: config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false, components: ids)
        #expect(try StorageTransfer.info(nvm)?.st_dev != StorageTransfer.info(config.home)?.st_dev)
    }
    try install()
    try write("mine", to: nvm + "/file")
    _ = try actions.uninstall(config: config, scope: .user, unload: false, dryRun: false)
    #expect(!fm.fileExists(atPath: nvm) && !fm.fileExists(atPath: ollama))
    try install()
    #expect(try String(contentsOfFile: nvm + "/file", encoding: .utf8) == "mine")
    _ = try actions.restore(config: config, dryRun: false)
    #expect(try String(contentsOfFile: nvm + "/file", encoding: .utf8) == "mine")
    #expect(try StorageTransfer.info(nvm)?.st_dev == StorageTransfer.info(config.home)?.st_dev)
    // The restored folder is the user's.
    #expect(getxattr(nvm, "io.github.rudironsoni.macos-offload.made-here", nil, 0, 0, XATTR_NOFOLLOW) < 0)
}

// MARK: - launchers

private struct Output { let exitCode: Int32; let stdout: String; let stderr: String }

/// An install with these components, whose folders are not mounted, and links to the built tool.
private struct Lab {
    let config: StorageConfig
    var env: [String: String]
    let bin: String
    let tool: String

    init(_ ids: [String], connected: Bool = false, uuid: String? = nil) throws {
        tool = try #require(builtTool())
        config = StorageConfig(root: try engineTemporaryDirectory() + "/disk", home: try engineTemporaryDirectory())
        bin = config.home + "/bin"
        try fm.createDirectory(atPath: config.root, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: config.shimDirectory, withIntermediateDirectories: true)
        let volume = try MountActions().detectVolume(of: config.root)
        // Without the relative path nobody can look the volume up. That stands for a disk that is away.
        // Temporary folders are on the data volume, which the kernel shows below / too.
        let relative = connected ? "private" + config.root.replacingOccurrences(of: "/private/var/", with: "/var/") : nil
        try MountLifecycleFiles.write(configuration: MountConfiguration(rootPath: config.root, volumeUUID: volume.uuid,
            volumeRelativePath: relative, components: ids), config: config, fileManager: .default)
        for (_, name) in ToolLaunchers.commands {
            try fm.createSymbolicLink(atPath: config.shimDirectory + "/" + name, withDestinationPath: tool)
        }
        env = ["PATH": config.shimDirectory + ":" + bin + ":/usr/bin:/bin", "HOME": config.home]
        for name in ["PNPM_HOME", "XDG_DATA_HOME", "npm_config_store_dir", "pnpm_config_store_dir", "GOCACHE", "GOMODCACHE",
                     "npm_config_cache", "NPM_CONFIG_CACHE"] { env[name] = "" }
    }

    func run(_ words: String..., with more: [String: String] = [:]) throws -> Output {
        let result = try SystemCommandRunner().run("/usr/bin/env", arguments: words, environment: env.merging(more) { $1 }, timeoutSeconds: 60)
        return Output(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
    }

    func pullDisk() throws { try fm.moveItem(atPath: config.root, toPath: config.root + "-away") }
}

@Test func aProgramThatIsPerhapsOnTheMissingDiskIsNotCalledAbsent() throws {
    let empty = ["PATH": "/bin"]
    for id in ["nvm", "mise"] {
        let lab = try Lab([id, "npm", "go"])
        try lab.pullDisk()
        let path = ["PATH": lab.config.shimDirectory + ":/bin"]
        let npm = try lab.run("npm", "install", with: path)
        #expect(npm.exitCode == 69 && npm.stderr.contains("npm not found") && npm.stderr.contains("may be on the SSD, which is offline"), "\(npm)")
        // nvm has no go, and nothing here has brew.
        #expect(try lab.run("go", with: path).exitCode == (id == "mise" ? 69 : 127))
        #expect(try lab.run("brew", with: path).exitCode == 127)
    }
    // The disk is there, only the folder is not mounted.
    let connected = try Lab(["nvm", "npm"], connected: true)
    let there = try connected.run("npm", with: ["PATH": connected.config.shimDirectory + ":/bin"])
    #expect(there.exitCode == 69 && !there.stderr.contains("offline") && there.stderr.contains("mounts status"), "\(there)")
    // Without nvm and mise it is simply not installed.
    let plain = try Lab(["npm"])
    let gone = try plain.run("npm", with: empty.merging(["PATH": plain.config.shimDirectory + ":/bin"]) { $1 })
    #expect(gone.exitCode == 127 && gone.stderr.contains("npm not found after the launcher"))
}

@Test func onlyAMissingDiskIsCalledOffline() throws {
    for connected in [true, false] {
        let lab = try Lab(["go", "npm"], connected: connected)
        for id in ["go", "npm"] { try fm.createDirectory(atPath: lab.config.root + "/Tools/" + id, withIntermediateDirectories: true) }
        for name in ["go", "npm"] { try write("#!/bin/sh\necho ran\n", to: lab.bin + "/" + name, mode: 0o755) }
        #expect(try lab.run("go").stderr.isEmpty)
        try lab.pullDisk()
        let go = try lab.run("go", "build"), npm = try lab.run("npm", "install")
        #expect(go.stdout == "ran\n" && npm.exitCode == 69 && npm.stdout.isEmpty)
        for text in [go.stderr, npm.stderr] {
            #expect(text.contains("offline") != connected, "\(text)")
            #expect((text.contains("connected") && text.contains(lab.config.root) && text.contains("mounts status")) == connected, "\(text)")
        }
        #expect(go.stderr.contains("normal cache"))
    }
}

/// Stands in for pnpm. It answers one question and says that it ran for anything else.
private func fakePnpm(_ answer: String) -> String {
    """
    #!/bin/sh
    for word in "$@"; do
      if [ "$word" = config ]; then echo "$PWD|$*|$npm_config_manage_package_manager_versions|$COREPACK_ENABLE_NETWORK" >> "$HOME/asked"; \(answer); exit; fi
    done
    echo "ran $*"
    """
}

@Test func pnpmWithAnotherStoreNeedsNoDisk() throws {
    let lab = try Lab(["pnpm"])
    let pnpm = lab.bin + "/pnpm", asked = lab.config.home + "/asked", store = lab.config.home + "/Library/pnpm/store"
    for (answer, runs) in [("echo /mine/store", true), ("echo '~/mine'", true), ("echo ../store", true), ("echo undefined", false), ("echo", false),
                           ("echo '\(store)'", false), ("echo '~/Library/pnpm/store'", false), ("echo '\(store)/v10'", false),
                           ("echo /mine; exit 1", false)] {
        try write(fakePnpm(answer), to: pnpm, mode: 0o755)
        let result = try lab.run("pnpm", "install")
        #expect(result.exitCode == (runs ? 0 : 69) && result.stdout == (runs ? "ran install\n" : ""), "\(answer): \(result)")
        if !runs { #expect(result.stderr.contains("MACOS_OFFLOAD_SHIM_BYPASS=1") && result.stderr.contains("pnpm store"), "\(result.stderr)") }
    }
    try fm.removeItem(atPath: asked)
    try write(fakePnpm("echo /mine"), to: pnpm, mode: 0o755)
    // Only a call that would be refused asks.
    #expect(try lab.run("pnpm", "run", "dev").exitCode == 0)
    #expect(try lab.run("pnpm", "install", with: ["npm_config_store_dir": "/mine"]).exitCode == 0)
    #expect(try lab.run("pnpm", "install", "--store-dir", "/mine").exitCode == 0)
    #expect(try lab.run("pnpm", "install", "--store-dir=/mine").exitCode == 0)
    #expect(!fm.fileExists(atPath: asked))
    // The question is asked for the project of the command, and pnpm may fetch nothing for it.
    #expect(try lab.run("pnpm", "-C", "/tmp/a b", "add", "x").exitCode == 0)
    let question = try String(contentsOfFile: asked, encoding: .utf8)
    #expect(question.hasSuffix("|--dir /tmp/a b config get store-dir|false|0\n"), "\(question)")
}

@Test func aPnpmThatDoesNotAnswerIsNotWaitedForForever() throws {
    let lab = try Lab(["pnpm"])
    try write(fakePnpm("exec /bin/sleep 50"), to: lab.bin + "/pnpm", mode: 0o755)
    let start = Date()
    let result = try lab.run("pnpm", "install")
    #expect(result.exitCode == 69 && result.stderr.contains("MACOS_OFFLOAD_SHIM_BYPASS=1") && Date().timeIntervalSince(start) < 25)
}

/// The real program, when this Mac has one.
@Test func askingPnpmMakesNoFile() throws {
    guard let real = ["/opt/homebrew/bin/pnpm", "/usr/local/bin/pnpm"].first(where: fm.isExecutableFile) else { return }
    let lab = try Lab(["pnpm"])
    let project = lab.config.home + "/project", store = lab.config.home + "/Library/pnpm/store"
    try write("{\"name\":\"x\",\"version\":\"1.0.0\",\"packageManager\":\"pnpm@9.0.0\"}", to: project + "/package.json")
    try fm.createDirectory(atPath: store, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store)
    let folder = (real as NSString).deletingLastPathComponent
    let path = ["PATH": lab.config.shimDirectory + ":" + folder + ":/usr/bin:/bin"]
    let before = Set(fm.enumerator(atPath: lab.config.home)?.compactMap { $0 as? String } ?? [])
    #expect(try lab.run("pnpm", "-C", project, "install", with: path).exitCode == 69)
    #expect(Set(fm.enumerator(atPath: lab.config.home)?.compactMap { $0 as? String } ?? []) == before)
    // Read by every version from 10 on.
    try write("storeDir: \(lab.config.home)/mine\n", to: project + "/pnpm-workspace.yaml")
    #expect(try lab.run("pnpm", "-C", project, "store", "path", with: path).exitCode == 0)
}

// MARK: - launchers of programs that are gone

private func launchers(_ ids: [String], _ config: StorageConfig, path: [String], usual: [String] = []) -> ToolLaunchers {
    var launchers = ToolLaunchers(config: config, ids: ids)
    launchers.search = [config.home + "/.local/bin"] + path
    launchers.usual = usual
    return launchers
}

@Test func theLauncherOfAProgramThatIsGoneLeaves() throws {
    let config = StorageConfig(root: "/nowhere", home: try engineTemporaryDirectory())
    let bin = config.home + "/bin", folder = config.home + "/.local/bin/", tool = "/opt/x/macos-offload"
    for name in ["brew", "npm", "npx", "go"] { try write("", to: bin + "/" + name, mode: 0o755) }
    let tools = launchers(["homebrew", "npm", "go"], config, path: [bin])
    var undo: [() throws -> Void] = []
    _ = try tools.install(tool, dryRun: false, undo: &undo)
    #expect(ToolLaunchers.isLauncher(folder + "brew") && ToolLaunchers.isLauncher(folder + "npx"))

    for name in ["brew", "npx"] { try fm.removeItem(atPath: bin + "/" + name) }
    // Not ours, whatever its name is.
    try fm.removeItem(atPath: folder + "npx")
    try fm.createSymbolicLink(atPath: folder + "npx", withDestinationPath: "/gone/npx")
    undo = []
    let plan = try tools.install(tool, dryRun: true, undo: &undo)
    #expect(ToolLaunchers.isLauncher(folder + "brew") && undo.isEmpty)
    let done = try tools.install(tool, dryRun: false, undo: &undo)
    #expect(done.starts(with: plan) && done.contains { $0.contains("Remove") && $0.contains(folder + "brew") }, "\(plan) \(done)")
    #expect(!done.contains { $0.contains("for homebrew storage") })
    #expect(try StorageTransfer.info(folder + "brew") == nil && ToolLaunchers.isLauncher(folder + "go"))
    #expect(try fm.destinationOfSymbolicLink(atPath: folder + "npx") == "/gone/npx")
    // A later failure of the same install brings it back.
    for revert in undo.reversed() { try revert() }
    #expect(try fm.destinationOfSymbolicLink(atPath: folder + "brew") == tool)
}

@Test func aLauncherStaysWhileItsProgramCanComeBack() throws {
    let config = StorageConfig(root: "/nowhere", home: try engineTemporaryDirectory())
    let folder = config.home + "/.local/bin/", tool = "/opt/x/macos-offload"
    func stays(_ name: String, _ tools: ToolLaunchers) throws -> Bool {
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? fm.removeItem(atPath: folder + name)
        try fm.createSymbolicLink(atPath: folder + name, withDestinationPath: tool)
        var undo: [() throws -> Void] = []
        _ = try tools.install(tool, dryRun: false, undo: &undo)
        return try StorageTransfer.info(folder + name) != nil
    }
    // Its folder is on the disk, which is away.
    #expect(try stays("npm", launchers(["npm", "nvm"], config, path: [])))
    #expect(try stays("go", launchers(["go", "mise"], config, path: [])))
    #expect(try !stays("go", launchers(["go", "nvm"], config, path: [])))
    #expect(try !stays("brew", launchers(["homebrew", "nvm", "mise"], config, path: [])))
    // The PATH of a script or of ssh is short.
    try write("", to: config.home + "/usual/brew", mode: 0o755)
    #expect(try stays("brew", launchers(["homebrew"], config, path: [], usual: [config.home + "/usual"])))
    try write("", to: config.home + "/.nvm/versions/node/v24/bin/npm", mode: 0o755)
    try write("", to: config.home + "/.cargo/bin/cargo", mode: 0o755)
    #expect(try stays("npm", launchers(["npm"], config, path: [])))
    #expect(try stays("cargo", launchers(["cargo"], config, path: [])))
    #expect(try !stays("npx", launchers(["npm"], config, path: [])))
}

// MARK: - what the user is told

@Test func yourOwnOllamaModelsAreYours() throws {
    let tool = try #require(builtTool())
    let result = try SystemCommandRunner().run(tool, arguments: ["components", "--home", engineTemporaryDirectory()])
    func data(_ id: String) -> String {
        let lines = result.stdout.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix(id + "  [") }) else { return "" }
        return lines[start...].first { $0.contains("Data: ") } ?? ""
    }
    #expect(data("ollama").contains("yours") && data("ollama").contains("ollama create") && data("ollama").contains("cannot be downloaded again"))
    #expect(data("nvm").contains("global npm packages") && data("nvm").contains("can be downloaded again"))
    #expect(data("huggingface").hasSuffix("Data: can be downloaded again"))
}
