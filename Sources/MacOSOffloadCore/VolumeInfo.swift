import Foundation

/// What `diskutil info -plist` says about a volume. The text without `-plist` is for people and changes.
struct VolumeInfo: Decodable {
    let VolumeUUID: String?
    /// Empty when the volume is not mounted.
    let MountPoint: String?
    let VolumeName: String?
    let FilesystemType: String?
    let Locked: Bool?
    let BusProtocol: String?
    let Internal: Bool?

    var isAPFS: Bool { FilesystemType == "apfs" }

    /// `target` is a device, a mount point or a volume UUID.
    static func command(_ target: String) -> [String] { ["info", "-plist", target] }

    /// Nil when diskutil does not know the target.
    init?(_ result: ProcessResult) {
        guard result.succeeded,
              let info = try? PropertyListDecoder().decode(VolumeInfo.self, from: Data(result.stdout.utf8)) else { return nil }
        self = info
    }

    static func read(_ target: String, runner: CommandRunning) throws -> VolumeInfo? {
        VolumeInfo(try runner.run("/usr/sbin/diskutil", arguments: command(target), environment: [:], timeoutSeconds: 30))
    }
}
