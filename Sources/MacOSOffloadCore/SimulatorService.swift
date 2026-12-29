import Foundation

/// Apple's simulator service reads the runtimes only when it starts, and it runs on after the last
/// simulator. `simctl list` looks for itself, so it shows a runtime with which no simulator starts.
extension MountActions {
    private static let service = "com.apple.CoreSimulator.CoreSimulatorService"

    /// Before the runtimes change, so that a stop in between forgets nothing.
    func markRuntimesUnseen(_ mount: ManagedMount, config: StorageConfig) {
        guard mount.id == "runtimes", PathMatching.same(config.home, serviceHome) else { return }
        do { try change(config, orNew: true) { $0.runtimesUnseen = true } }
        catch { logger.error("cannot remember to restart the simulator service: \(describe(error), privacy: .public)") }
    }

    /// Ends the service when it has to read the runtimes again. macOS starts it when something needs it.
    /// Not while a simulator or a build runs, which would lose it: then this returns false, and the
    /// agent tries again.
    @discardableResult
    func showRuntimesToService(_ config: StorageConfig) -> Bool {
        guard PathMatching.same(config.home, serviceHome),
              MountLifecycleFiles.loadSnapshot(config: config, fileManager: fileManager)?.runtimesUnseen == true else { return true }
        guard let running = try? EjectPreparation(runner: runner).processes().filter({ $0.uid == getuid() }),
              !running.contains(where: { $0.isSimulator || ["xcodebuild", "simctl"].contains($0.name) }) else { return false }
        do {
            // It refuses when the service does not run, and then there is nothing to do.
            _ = try runner.run("/bin/launchctl", arguments: ["kill", "SIGTERM", "user/\(getuid())/\(Self.service)"], environment: [:], timeoutSeconds: 10)
            try change(config) { $0.runtimesUnseen = nil }
            return true
        } catch {
            logger.error("cannot restart the simulator service: \(describe(error), privacy: .public)")
            return false
        }
    }
}
