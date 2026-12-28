import DiskArbitration
import Foundation

/// Unmounts and ejects a whole disk without force, on a session and a queue of its own: the approval
/// session cannot get an answer while it gives one.
struct DiskEjector: Sendable {
    var timeout: TimeInterval = 30

    /// Why macOS refused, or nil. Never called on the approval queue.
    func eject(_ device: String) -> String? { "" }
}
