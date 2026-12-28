import Foundation

/// macOS asks on this queue whether the SSD may be unmounted. While an answer is pending, no other
/// answer of Disk Arbitration arrives, so work that can wait for one must run somewhere else.
enum DiskApproval {
    private static let key = DispatchSpecificKey<Bool>()

    static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "io.github.rudironsoni.macos-offload.disk-approval")
        queue.setSpecific(key: key, value: true)
        return queue
    }()

    static var isCurrentQueue: Bool { DispatchQueue.getSpecific(key: key) == true }
}
