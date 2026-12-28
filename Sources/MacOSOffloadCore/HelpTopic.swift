/// Which help text a command line asks for. Checked before anything runs.
public enum HelpTopic: Equatable, Sendable {
    case general, mounts, sim, xcodes, daemon, launchd

    private static let commands: Set<String> = [
        "setup", "doctor", "repair", "init", "mount", "unmount", "install-shims", "install-launchd", "uninstall-launchd",
        "eject", "components", "tools", "version"
    ]

    /// What follows "--" belongs to another program, and so does everything after wrap-xcrun,
    /// wrap-simctl and wrap-xcodebuild. An unknown command stays an error.
    public static func requested(by arguments: [String]) -> HelpTopic? {
        guard let command = arguments.first,
              arguments.dropFirst().prefix(while: { $0 != "--" }).contains(where: { ["-h", "--help"].contains($0) }) else { return nil }
        switch command {
        case "mounts": return .mounts
        case "sim": return .sim
        case "xcodes": return .xcodes
        case "daemon": return .daemon
        case "launchd": return .launchd
        default: return commands.contains(command) ? .general : nil
        }
    }
}
