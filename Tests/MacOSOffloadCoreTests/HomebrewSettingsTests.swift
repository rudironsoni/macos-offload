import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

private var fm: FileManager { .default }

private struct Brew {
    let world: ComponentWorld
    let settings: HomebrewSettings
    var config: StorageConfig { world.config }

    init(_ components: [String] = ["homebrew", "archives"]) throws {
        world = try ComponentWorld()
        _ = try world.install(ComponentRequest(only: components))
        settings = HomebrewSettings(config: world.config, shared: [])
    }

    /// As Homebrew reads it: line by line, and the last one wins.
    var cache: String? {
        (try? String(contentsOfFile: settings.file, encoding: .utf8))?.split(separator: "\n")
            .last { $0.hasPrefix("HOMEBREW_CACHE=") }.map { String($0.dropFirst("HOMEBREW_CACHE=".count)) }
    }
    var store: String { config.root + "/Tools/homebrew.noindex" }

    func agent() -> AgentLifecycle {
        AgentLifecycle(config: config, actions: world.actions, flusher: MountFlusher(state: world.state, syncer: RecordingSyncer()), grace: 0)
    }
    func write(_ text: String) throws {
        try fm.createDirectory(atPath: config.home + "/.homebrew", withIntermediateDirectories: true)
        try text.write(toFile: settings.file, atomically: true, encoding: .utf8)
    }
}

/// Homebrew has no fallback for a cache that is away, so the line has to go with the disk.
@Test func theCacheOfHomebrewFollowsTheDiskAlsoWithoutALauncher() throws {
    let brew = try Brew()
    #expect(brew.cache == nil, "without an agent nobody would take the line away")
    let agent = brew.agent()
    try agent.reconcile()
    #expect(brew.cache == brew.store)
    try fm.moveItem(atPath: brew.config.root, toPath: brew.config.root + ".away")
    #expect(throws: CommandError.self) { try agent.reconcile() }
    #expect(brew.cache == nil && !fm.fileExists(atPath: brew.config.home + "/.homebrew"))
    try fm.moveItem(atPath: brew.config.root + ".away", toPath: brew.config.root)
    try agent.reconcile()
    #expect(brew.cache == brew.store)
    // Nothing changed, so the file is not written again.
    let before = try fm.attributesOfItem(atPath: brew.settings.file)[.systemFileNumber] as? Int
    try agent.reconcile()
    #expect(try fm.attributesOfItem(atPath: brew.settings.file)[.systemFileNumber] as? Int == before)
}

@Test func aStoreThatIsMissingOrNotSelectedIsNotUsed() throws {
    let brew = try Brew()
    let agent = brew.agent()
    try agent.reconcile()
    try fm.removeItem(atPath: brew.store)
    try? agent.reconcile()
    #expect(brew.cache == nil)
    let other = try Brew(["archives"])
    try other.agent().reconcile()
    #expect(!fm.fileExists(atPath: other.settings.file))
}

@Test func theOtherSettingsOfTheUserStay() throws {
    let brew = try Brew()
    for text in ["HOMEBREW_NO_ANALYTICS=1\n", "# mine", ""] {
        try brew.write(text)
        try brew.settings.set("/x")
        #expect(brew.cache == "/x")
        try brew.settings.set("/y")
        #expect(brew.cache == "/y")
        try brew.settings.set(nil)
        let left = try? String(contentsOfFile: brew.settings.file, encoding: .utf8)
        #expect(left?.trimmingCharacters(in: .newlines) ?? "" == text.trimmingCharacters(in: .newlines))
    }
}

/// The file wins over everything, so a choice of the user must keep the line out.
@Test func aCacheThatTheUserChoseWins() throws {
    let brew = try Brew()
    try brew.write("HOMEBREW_CACHE=/mine\n")
    try brew.agent().reconcile()
    #expect(try String(contentsOfFile: brew.settings.file, encoding: .utf8) == "HOMEBREW_CACHE=/mine\n")

    try brew.write("")
    let shared = brew.config.home + "/shared.env"
    try "HOMEBREW_CACHE=/mine\n".write(toFile: shared, atomically: true, encoding: .utf8)
    try HomebrewSettings(config: brew.config, shared: [shared]).set("/x")
    #expect(brew.cache == nil)

    try fm.removeItem(atPath: brew.settings.file)
    try fm.createSymbolicLink(atPath: brew.settings.file, withDestinationPath: shared)
    #expect(throws: CommandError.self) { try brew.settings.set("/x") }
    // The agent goes on with everything else.
    try brew.agent().reconcile()
    #expect(try String(contentsOfFile: shared, encoding: .utf8) == "HOMEBREW_CACHE=/mine\n")
}

/// A setting in the shell loses against the file. An install and a launcher see it.
@Test func aCacheSetInTheShellWins() throws {
    let brew = try Brew()
    let agent = brew.agent()
    try agent.reconcile()
    var actions = brew.world.actions
    func install(_ environment: [String: String]) throws {
        actions.environment = environment.merging(["HOME": brew.config.home]) { $1 }
        _ = try actions.install(config: brew.config, toolPath: "/tmp/macos-offload", scope: .user, load: false, dryRun: false)
        try agent.reconcile()
    }
    try install(["HOMEBREW_CACHE": "/mine"])
    #expect(brew.cache == nil)
    try install([:])
    #expect(brew.cache == brew.store)
    // Not choices: ours, the normal one, and what Homebrew gives to the programs that it starts.
    try install(["HOMEBREW_CACHE": brew.store])
    try install(["HOMEBREW_CACHE": brew.config.home + "/Library/Caches/Homebrew"])
    try install(["HOMEBREW_CACHE": "/any", "HOMEBREW_BREW_FILE": "/opt/homebrew/bin/brew"])
    #expect(brew.cache == brew.store)
}

@Test func removingHomebrewTakesItsLineAway() throws {
    let brew = try Brew()
    try brew.agent().reconcile()
    try #require(brew.cache == brew.store)
    let plan = brew.world.actions.removeCommands(["homebrew"], whole: false, config: brew.config, dryRun: true).lines
    #expect(plan.contains { $0.contains("HOMEBREW_CACHE") } && brew.cache == brew.store)
    _ = try brew.world.actions.uninstall(config: brew.config, scope: .user, unload: false, dryRun: false)
    #expect(brew.cache == nil)
}

/// Only what we wrote goes. An editor can also save the file without its last line break.
@Test func whatTheUserWroteNextToOurLineStays() throws {
    let brew = try Brew()
    func text() -> String? { try? String(contentsOfFile: brew.settings.file, encoding: .utf8) }
    func edit(_ change: (String) -> String) throws {
        try? fm.removeItem(atPath: brew.settings.file)
        try brew.write("HOMEBREW_NO_ANALYTICS=1\n")
        try brew.settings.set("/x")
        try brew.write(change(try #require(text())))
        try brew.settings.set(nil)
    }
    try edit { $0.replacingOccurrences(of: "HOMEBREW_CACHE=/x", with: "HOMEBREW_CACHE=/mine") }
    #expect(brew.cache == "/mine")
    try brew.settings.set("/y")
    #expect(brew.cache == "/mine", "a changed line is a choice")

    try edit { $0.replacingOccurrences(of: "HOMEBREW_CACHE=/x", with: "HOMEBREW_NO_EMOJI=1\nHOMEBREW_CACHE=/x") }
    #expect(text() == "HOMEBREW_NO_ANALYTICS=1\nHOMEBREW_NO_EMOJI=1\n")
    try edit { String($0.dropLast()) }
    #expect(brew.cache == nil && text()?.hasPrefix("HOMEBREW_NO_ANALYTICS=1") == true)
    try edit { $0.replacingOccurrences(of: "\n", with: "\r\n") }
    #expect(text() == "HOMEBREW_NO_ANALYTICS=1\r\n")
    // Half of ours is missing, and then comes another setting.
    try edit { $0 + "HOMEBREW_NO_EMOJI=1\n" + $0 }
    #expect(text() == "HOMEBREW_NO_ANALYTICS=1\nHOMEBREW_NO_EMOJI=1\nHOMEBREW_NO_ANALYTICS=1\n")
}

/// The agent and a launcher are two programs. Without a lock the agent puts back what the launcher took away.
@Test func theAgentCannotOverwriteAChoiceThatComesInBetween() throws {
    let brew = try Brew()
    let folder = open(brew.config.applicationSupportDirectory, O_RDONLY)
    try #require(folder >= 0 && flock(folder, LOCK_EX) == 0)
    let isDone = LockedBox(false)
    let settings = brew.settings
    Thread.detachNewThread {
        try? settings.set("/x")
        isDone.update { $0 = true }
    }
    usleep(300_000)
    #expect(!isDone.value && brew.cache == nil)
    try Data().write(to: URL(fileURLWithPath: brew.config.applicationSupportDirectory + "/homebrew-cache-is-set"))
    flock(folder, LOCK_UN)
    close(folder)
    waitFor("the agent") { isDone.value }
    #expect(brew.cache == nil)
}

/// A long copy has the lock, and the agent waits for it. The disk can go away meanwhile.
@Test func theLineGoesAlsoWhileTheAgentWaitsForTheLock() throws {
    let brew = try Brew()
    let context = MountAgentContext(actions: brew.world.actions, config: brew.config, effectiveRoot: EffectiveRootCache(), flusher: MountFlusher())
    let lock = LifecycleLock(config: brew.config)
    try lock.acquire()
    defer { lock.release() }
    context.trigger()
    waitFor("the line") { brew.cache == brew.store }
    try fm.moveItem(atPath: brew.config.root, toPath: brew.config.root + ".away")
    context.send(.pathLost(device: "disk9"))
    waitFor("the end of the line") { brew.cache == nil }
    #expect(brew.cache == nil)
}
