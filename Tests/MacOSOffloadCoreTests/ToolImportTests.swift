import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }
private let layered = ["cargo", "go", "gradle"]

private func put(_ path: String, _ text: String = "x", bytes: Int = 0) throws {
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8 + Array(repeating: 32, count: bytes)).write(to: URL(fileURLWithPath: path))
}

private extension ComponentWorld {
    func transfer(_ id: String, _ path: String, _ action: String = "import", dryRun: Bool = false) throws -> String {
        try actions.transferTool(id, action: action, path: path, config: config, dryRun: dryRun)
    }

    /// The folders where the tool looks with the settings of `tools run` and `tools env`.
    func environment(_ id: String) throws -> [String: String] {
        let tool = try #require(ToolStorage.all.first { $0.id == id })
        var command = [id], environment: [String: String] = [:]
        try tool.apply(tool.directory(config, saved()), home: config.home, command: &command, env: &environment)
        return environment
    }

    func store(_ id: String) throws -> String { try #require(ToolStorage.all.first { $0.id == id }).directory(config, saved()) }

    /// Regular files on the disk that hold this text.
    func filesOnDisk(with text: String) throws -> [String] {
        let tools = config.root + "/Tools"
        return try fm.subpathsOfDirectory(atPath: tools).filter { path in
            guard let node = try StorageTransfer.info(tools + "/" + path), node.st_mode & S_IFMT == S_IFREG else { return false }
            return try String(contentsOfFile: tools + "/" + path, encoding: .utf8).contains(text)
        }
    }

    /// The caches of cargo, go and gradle in their usual places, by the variable that leads to them.
    func fillUsualCaches(bytes: Int = 0) throws -> [(id: String, variable: String, file: String)] {
        let files: [(String, String, String, String)] = [
            ("cargo", "CARGO_HOME", ".cargo/registry/index/i", "/registry/index/i"),
            ("cargo", "CARGO_HOME", ".cargo/registry/cache/c", "/registry/cache/c"),
            ("cargo", "CARGO_HOME", ".cargo/git/db/d", "/git/db/d"),
            ("cargo", "CARGO_HOME", ".cargo/git/checkouts/k", "/git/checkouts/k"),
            ("go", "GOCACHE", "Library/Caches/go-build/00/b", "/00/b"),
            ("go", "GOCACHE", "Library/Caches/go-build/ff/b", "/ff/b"),
            ("go", "GOMODCACHE", "go/pkg/mod/cache/download/m", "/cache/download/m"),
            ("go", "GOMODCACHE", "go/pkg/mod/a.b/c@v1/f", "/a.b/c@v1/f"),
            ("gradle", "GRADLE_USER_HOME", ".gradle/caches/modules-2/g", "/caches/modules-2/g"),
            ("gradle", "GRADLE_USER_HOME", ".gradle/wrapper/dists/gradle-9.1-bin/h", "/wrapper/dists/gradle-9.1-bin/h")
        ]
        for file in files { try put(config.home + "/" + file.2, bytes: bytes) }
        // Go keeps its modules read-only.
        let module = config.home + "/go/pkg/mod/a.b/c@v1"
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: module + "/f")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: module)
        return files.map { ($0.0, $0.1, $0.3) }
    }

    func check(_ files: [(id: String, variable: String, file: String)], _ comment: Comment = "") throws {
        for file in files {
            let folder = try #require(try environment(file.id)[file.variable])
            #expect(fm.fileExists(atPath: folder + file.file), "\(file) \(comment)")
        }
    }
}

@Test func everyPrintedImportPutsTheFilesWhereTheToolLooks() throws {
    let world = try ComponentWorld()
    let files = try world.fillUsualCaches(bytes: 2_000_000)
    _ = try world.install(ComponentRequest(only: layered))
    // A new shell asks for the settings, which already puts links in the stores.
    try put(world.config.home + "/.gradle/gradle.properties", "secret=1")
    for id in layered { _ = try world.environment(id) }
    func commands() throws -> [[String]] {
        try world.actions.cleanToolCaches(config: world.config, dryRun: true).flatMap { $0.split(separator: "\n") }.compactMap { line in
            let words = line.split(separator: " ").map(String.init)
            guard words.starts(with: ["macos-offload", "tools", "import"]), words.count > 4, words[3] != "ID" else { return nil }
            return [words[3], words[4].trimmingCharacters(in: ["'"])]
        }
    }
    let printed = try commands()
    #expect(printed.map(\.last) == [".cargo/registry", ".cargo/git", "Library/Caches/go-build", "go/pkg/mod", ".gradle/caches", ".gradle/wrapper/dists"]
        .map { world.config.home + "/" + $0 })
    func advice() throws -> [String] {
        try world.actions.cleanToolCaches(config: world.config, dryRun: true).filter { $0.hasPrefix("To keep") }
    }
    for command in printed {
        // The store of the tool already has another cache after the first import.
        let said = try advice()
        #expect(said.count == 1 && said[0].contains("The place of that cache on the SSD must still be empty"), "\(said)")
        _ = try world.transfer(command[0], command[1])
    }
    try world.check(files)
    #expect(try commands().isEmpty && advice().isEmpty, "nothing is left to import")
    #expect(try world.actions.cleanToolCaches(config: world.config, dryRun: true).contains { $0.hasPrefix("These files are not copied") })
    #expect(fm.fileExists(atPath: world.config.home + "/.cargo/registry/index/i"), "the source stays")
    #expect(try !fm.contentsOfDirectory(atPath: world.config.root + "/Tools").contains { $0.hasPrefix(".offload-") })
}

@Test func theWholeFolderOfAToolLandsRightWithoutSignIns() throws {
    let world = try ComponentWorld()
    let files = try world.fillUsualCaches().filter { $0.variable != "GOCACHE" }
    let home = world.config.home
    for file in [".cargo/credentials.toml", ".cargo/config.toml", ".cargo/bin/x", ".gradle/gradle.properties", ".gradle/develocity/keys.properties", "go/bin/x", "go/src/x"] {
        try put(home + "/" + file, "secret")
    }
    _ = try world.install(ComponentRequest(only: layered))
    for (id, folder) in [("cargo", ".cargo"), ("go", "go"), ("gradle", ".gradle")] {
        let plan = try world.transfer(id, home + "/" + folder, dryRun: true)
        #expect(plan.contains("Everything else in \(home)/\(folder) stays"), "\(plan)")
        #expect(try fm.contentsOfDirectory(atPath: world.store(id)).isEmpty)
        #expect(try world.transfer(id, home + "/" + folder) == plan)
    }
    try world.check(files)
    #expect(try world.filesOnDisk(with: "secret").isEmpty)
    // The tools still find these on this Mac.
    let cargo = try #require(try world.environment("cargo")["CARGO_HOME"]), gradle = try #require(try world.environment("gradle")["GRADLE_USER_HOME"])
    #expect(try fm.destinationOfSymbolicLink(atPath: cargo + "/credentials.toml") == home + "/.cargo/credentials.toml")
    #expect(try fm.destinationOfSymbolicLink(atPath: gradle + "/gradle.properties") == home + "/.gradle/gradle.properties")
}

/// Copies in other places are known by what is in them. An export is one of them.
@Test func anImportKnowsACopyByItsContents() throws {
    let world = try ComponentWorld()
    let files = try world.fillUsualCaches()
    _ = try world.install(ComponentRequest(only: layered))
    let copies = try engineTemporaryDirectory()
    let home = world.config.home
    for command in [("cargo", ".cargo"), ("go", "go/pkg/mod"), ("go", "Library/Caches/go-build"), ("gradle", ".gradle")] {
        _ = try world.transfer(command.0, home + "/" + command.1)
    }
    for id in layered { _ = try world.transfer(id, copies + "/" + id, "export") }
    let other = try ComponentWorld()
    _ = try other.install(ComponentRequest(only: layered))
    for id in layered { _ = try other.transfer(id, copies + "/" + id) }
    try other.check(files, "from an export")

    let inner = try ComponentWorld()
    _ = try inner.install(ComponentRequest(only: layered))
    for (id, folder) in [("cargo", "registry"), ("cargo", "git"), ("go", "modules"), ("go", "build"), ("gradle", "caches"), ("gradle", "wrapper/dists")] {
        try fm.moveItem(atPath: copies + "/\(id)/\(folder)", toPath: copies + "/moved")
        _ = try inner.transfer(id, copies + "/moved")
        try StorageTransfer.removeTree(copies + "/moved")
    }
    try inner.check(files, "from inner folders")
}

@Test func anImportRefusesWhatItDoesNotKnow() throws {
    let world = try ComponentWorld()
    _ = try world.install(ComponentRequest(only: layered))
    let folder = try engineTemporaryDirectory()
    func refusal(_ id: String, _ path: String) throws -> String {
        try #require(#expect(throws: CommandError.self) { try world.transfer(id, path) }).message
    }
    try put(folder + "/notes/x")
    for id in layered {
        let text = try refusal(id, folder)
        #expect(text.contains("cannot tell") && text.contains(folder) && text.contains("Nothing was copied"), "\(text)")
        #expect(try fm.contentsOfDirectory(atPath: world.store(id)).isEmpty)
    }
    // Neither is a project with folders of the same name, or another folder of the tool.
    let home = world.config.home
    try put(folder + "/project/db/d")
    try put(folder + "/project/index/i")
    try put(home + "/.gradle/daemon/9.1/log")
    try put(home + "/.gradle/caches/modules-2/g")
    for (id, path) in [("cargo", folder + "/project"), ("gradle", home + "/.gradle/daemon")] {
        #expect(try refusal(id, path).contains("cannot tell"))
        #expect(try fm.contentsOfDirectory(atPath: world.store(id)).isEmpty)
    }
    // A link in the usual place is not followed.
    try put(folder + "/registry/index/i")
    try put(folder + "/registry/cache/c")
    try fm.createDirectory(atPath: home + "/.cargo", withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: home + "/.cargo/registry", withDestinationPath: folder + "/registry")
    try put(home + "/.cargo/git/db/d")
    #expect(try refusal("cargo", home + "/.cargo").contains("\(home)/.cargo/registry is a link"))
    // Files that are there already stay.
    _ = try world.transfer("cargo", folder + "/registry")
    #expect(try refusal("cargo", folder + "/registry").contains("refusing to replace"))
    _ = try world.transfer("cargo", home + "/.cargo/git")
    #expect(try fm.contentsOfDirectory(atPath: world.store("cargo")).sorted().filter { !$0.hasPrefix(".") } == ["git", "registry"])
}

// MARK: - CocoaPods

@Test func theOldCacheOfCocoaPodsIsOfferedLikeTheOthers() throws {
    let world = try ComponentWorld()
    let old = world.config.home + "/Library/Caches/CocoaPods"
    try put(old + "/Pods/Release/p", bytes: 2_000_000)
    let said = LockedBox([String]())
    var setup = Setup(runner: world.runner, ask: { _ in nil }, say: { line in said.update { $0.append(line) } })
    setup.actions = world.actions
    setup.applications = try engineTemporaryDirectory()
    var options = Setup.Options(toolPath: "/tmp/macos-offload")
    (options.load, options.shell, options.yes, options.dryRun) = (false, false, true, true)
    try setup.run(config: world.config, options: options)
    #expect(said.value.contains { $0.contains("~/Library/Caches/CocoaPods") && $0.hasSuffix("2 MB") }, "\(said.value)")

    _ = try world.install(ComponentRequest(only: ["cocoapods"]))
    let lines = try world.actions.cleanToolCaches(config: world.config, dryRun: true)
    #expect(lines.contains { $0.hasPrefix("Delete the old cocoapods cache at \(old)") }, "\(lines)")
    #expect(lines.contains { $0.contains("macos-offload tools import cocoapods \(old.shellQuoted)") }, "\(lines)")
    _ = try world.transfer("cocoapods", old)
    let folder = try #require(try world.environment("cocoapods")["CP_CACHE_DIR"])
    #expect(fm.fileExists(atPath: folder + "/Pods/Release/p"))

    // pod still uses the folder that its own settings name.
    try put(world.config.home + "/.cocoapods/config.yaml", "cache_root: \(old)\n")
    let kept = try world.actions.cleanToolCaches(config: world.config, dryRun: false)
    #expect(kept.contains { $0.hasPrefix("Keep the cocoapods cache") && $0.contains("config.yaml") } && fm.fileExists(atPath: old), "\(kept)")
    try fm.removeItem(atPath: world.config.home + "/.cocoapods")
    #expect(try world.actions.cleanToolCaches(config: world.config, dryRun: false).contains { $0.hasPrefix("Deleted the old cocoapods cache") })
}
