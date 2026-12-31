import Foundation
import IOKit

/// How a command ejects the SSD and knows that it left.
protocol DiskExiting: Sendable {
    /// Why macOS refused, or nil.
    func eject(_ device: String) throws -> String?
    /// Whether macOS knows this disk, for example "disk7s1".
    func isConnected(_ device: String) throws -> Bool
}

/// The way of Finder and of the agent. diskutil waits as long as macOS shows
/// a password window for any disk image.
struct ArbitrationDiskExit: DiskExiting {
    func eject(_ device: String) -> String? { DiskEjector().eject(device) }

    func isConnected(_ device: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, DiskFamily.name(device)))
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }
}

/// For injected runners, where no disk exists.
struct CommandDiskExit: DiskExiting {
    let runner: CommandRunning

    func eject(_ device: String) throws -> String? {
        let result = try runner.run("/usr/sbin/diskutil", arguments: ["eject", device], environment: [:])
        return result.succeeded ? nil : result.stderr
    }

    func isConnected(_ device: String) throws -> Bool {
        struct Inventory: Decodable { let AllDisks: [String] }
        let result = try runner.run("/usr/sbin/diskutil", arguments: ["list", "-plist"], environment: [:])
        guard result.succeeded else { throw CommandError("cannot list the disks", exitCode: 75) }
        return try PropertyListDecoder().decode(Inventory.self, from: Data(result.stdout.utf8)).AllDisks.contains(DiskFamily.name(device))
    }
}

enum DiskExitFactory {
    static func matching(_ runner: CommandRunning) -> DiskExiting {
        runner is SystemCommandRunner ? ArbitrationDiskExit() : CommandDiskExit(runner: runner)
    }
}
