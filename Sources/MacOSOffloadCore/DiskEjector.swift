import DiskArbitration
import Foundation

/// Unmounts and ejects a whole disk without force, on a session and a queue of its own: the approval
/// session cannot get an answer while it gives one.
struct DiskEjector: Sendable {
    var timeout: TimeInterval = 30

    /// Why macOS refused, or nil. `volume` is "disk7s1" or "/dev/disk7s1". Everything on its physical disk leaves.
    func eject(_ volume: String) -> String? {
        let device = DiskFamily.name(volume)
        guard !DiskApproval.isCurrentQueue else { return "a disk cannot be ejected on the approval queue" }
        let chain = DiskFamily.chain(device)
        guard chain.count > 1, let physical = chain.last, let table = try? SystemMountState().mounts(),
              let session = DASessionCreate(kCFAllocatorDefault) else { return "macOS does not say which disk \(device) is on" }
        DASessionSetDispatchQueue(session, DispatchQueue(label: "io.github.rudironsoni.macos-offload.disk-eject"))
        defer { DASessionSetDispatchQueue(session, nil) }
        // A container is a whole disk of its own, and leaves with the physical one only when it is unmounted.
        let own = table.first { DiskFamily.name($0.device) == device }.map { [$0] } ?? []
        let mounted = Set((own + DiskFamily.siblings(of: device, in: table)).compactMap { entry -> String? in
            let digits = DiskFamily.name(entry.device).dropFirst("disk".count).prefix(while: \.isNumber)
            return digits.isEmpty ? nil : "disk" + digits
        }).sorted()
        for whole in mounted {
            if let refusal = ask(session, whole, { disk, context in
                DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), diskAnswer, context)
            }) { return refusal }
        }
        return ask(session, physical) { disk, context in
            DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), diskAnswer, context)
        }
    }

    private func ask(_ session: DASession, _ name: String, _ request: (DADisk, UnsafeMutableRawPointer) -> Void) -> String? {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, name) else { return "\(name) is gone" }
        let answer = DiskAnswer()
        // The callback gives this back, also when it comes too late for us.
        request(disk, Unmanaged.passRetained(answer).toOpaque())
        guard answer.done.wait(timeout: .now() + timeout) == .success else { return "macOS did not answer in time" }
        return answer.refusal
    }
}

private final class DiskAnswer: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    var refusal: String?
}

private func diskAnswer(_ disk: DADisk, _ dissenter: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let answer = Unmanaged<DiskAnswer>.fromOpaque(context).takeRetainedValue()
    if let dissenter {
        let status = UInt32(bitPattern: DADissenterGetStatus(dissenter))
        answer.refusal = DADissenterGetStatusString(dissenter) as String? ?? "macOS says no (0x\(String(status, radix: 16)))"
    }
    answer.done.signal()
}
