import Foundation

/// A copy or a detach must not stop because nobody touches the Mac. macOS ends this by itself when
/// the process ends, so Ctrl-C needs nothing.
public enum KeepAwake {
    private static let changes: Set<String> = [
        "setup", "init", "install", "repair", "uninstall", "restore", "recover", "compact", "eject", "import", "export", "adopt", "clean", "runtime-import"
    ]

    public static func during<T>(_ arguments: [String], _ work: () throws -> T) rethrows -> T {
        guard let name = longCommand(arguments) else { return try work() }
        // The display can sleep, and so can the Mac when somebody asks for it.
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "macos-offload " + name)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        return try work()
    }

    private static func longCommand(_ arguments: [String]) -> String? {
        guard let first = arguments.first, !arguments.contains("--dry-run") else { return nil }
        if changes.contains(first) { return first }
        guard ["mounts", "components", "tools", "xcodes"].contains(first), arguments.count > 1, changes.contains(arguments[1]) else { return nil }
        return first + " " + arguments[1]
    }
}
