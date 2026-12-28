import DiskArbitration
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

/// Asks to be asked before macOS unmounts the volume with the saved UUID, and no other volume.
final class DiskApprovalListener: @unchecked Sendable {
    typealias Decision = @Sendable (String) -> String?
    private let decide: Decision
    private let session: DASession
    private let lock = NSLock()
    private var uuid: CFUUID?

    init?(decide: @escaping Decision) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
        self.decide = decide
        DASessionSetDispatchQueue(session, DiskApproval.queue)
    }

    /// An install can come, go or move to another disk while the agent runs. Without a real volume
    /// UUID nothing is registered: macOS would ask about every disk.
    func watch(_ saved: String?) {
        let next = saved.flatMap { UUID(uuidString: $0) == nil ? nil : CFUUIDCreateFromString(kCFAllocatorDefault, $0 as CFString) }
        lock.withLock {
            guard next.map({ String(CFUUIDCreateString(nil, $0)) }) != uuid.map({ String(CFUUIDCreateString(nil, $0)) }) else { return }
            let context = Unmanaged.passUnretained(self).toOpaque()
            if uuid != nil { DAUnregisterCallback(session, unsafeBitCast(approveUnmount, to: UnsafeMutableRawPointer.self), context) }
            uuid = next
            guard let next else { return }
            let match = [kDADiskDescriptionVolumeUUIDKey: next] as CFDictionary
            DARegisterDiskUnmountApprovalCallback(session, match, approveUnmount, context)
        }
    }

    var isWatching: Bool { lock.withLock { uuid != nil } }

    fileprivate func answer(_ disk: DADisk) -> Unmanaged<DADissenter>? {
        guard let name = DADiskGetBSDName(disk), let refusal = decide(String(cString: name)) else { return nil }
        // kDAReturnBusy. diskutil shows only our PID, so the agent also sends a notification.
        return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(bitPattern: 0xF8DA_0002), refusal as CFString))
    }
}

/// One value, because macOS compares the pointer when it is unregistered.
private let approveUnmount: DADiskUnmountApprovalCallback = { disk, context in
    guard let context else { return nil }
    return Unmanaged<DiskApprovalListener>.fromOpaque(context).takeUnretainedValue().answer(disk)
}
