import Foundation

extension Components {
    /// "a, b. To add: macos-offload mounts install --only a,b"
    static func toAdd(_ ids: [String]) -> String {
        let risky = ids.contains { component($0)?.tier == .yolo }
        return "\(ids.joined(separator: ", ")). To add: macos-offload mounts install\(risky ? " --profile yolo" : "") --only \(ids.joined(separator: ","))"
    }

    /// For data that nothing can download or build again.
    static func backupNotice(_ ids: [String]) -> String? {
        let names = [ids.contains("archives") ? "Archives" : nil,
                     ids.contains("devices") || ids.contains("test-devices") ? "simulator data" : nil].compactMap { $0 }
        guard let first = names.first else { return nil }
        let title = first.prefix(1).uppercased() + first.dropFirst() + names.dropFirst().map { " and " + $0 }.joined()
        return title + " cannot be made again. The image and its backup are both on this one SSD, "
            + "and a backup of only this Mac no longer covers them. Keep another backup of the SSD."
    }
}
