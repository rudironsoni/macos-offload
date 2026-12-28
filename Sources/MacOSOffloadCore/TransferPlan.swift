import Foundation

extension Components {
    /// "a, b. To add: macos-offload mounts install --only a,b"
    static func toAdd(_ ids: [String]) -> String {
        let risky = ids.contains { component($0)?.tier == .yolo }
        return "\(ids.joined(separator: ", ")). To add: macos-offload mounts install\(risky ? " --profile yolo" : "") --only \(ids.joined(separator: ","))"
    }
}
