import Darwin
import Foundation

/// Releases an attached image that nobody should use any more. `mountPoint` is the managed folder
/// that shows it, or nil for a leftover.
protocol ImageReleasing: Sendable {
    func plan(_ attachment: DiskImageAttachment, device: String, at mountPoint: String?, force: Bool) -> String
    func attempt(_ attachment: DiskImageAttachment, device: String, at mountPoint: String?, force: Bool) throws -> ImageReleaseAttempt
}

/// What one try did.
struct ImageReleaseAttempt: Sendable {
    /// Why macOS did not let go of the image. Nil when it is gone, also when it went away by itself.
    var refusal: String?
    /// We closed its volumes without force, so everything in them was written.
    var unmounted = false
    /// We ejected it.
    var ejected = false
}

extension ImageReleasing {
    /// macOS itself opens a volume for a moment, for example to index it. Its reasons differ, so any
    /// refusal is tried again until the time is up.
    func release(_ attachment: DiskImageAttachment, device: String, force: Bool, patience: TimeInterval = 5) throws {
        let deadline = ContinuousClock.now + .seconds(patience)
        while let refusal = try attempt(attachment, device: device, at: nil, force: force).refusal {
            guard ContinuousClock.now < deadline else { throw CommandError(refusal, exitCode: 75) }
            usleep(200_000)
        }
    }
}

/// macOS gives a freed disk number to the next disk that is connected. An SSD that comes back
/// can so get the number of an image that its unplug left behind, and `diskutil eject` would then
/// eject the SSD: it looks the number up long after our check. While a device is open, macOS
/// does not reuse its number, and an eject through the open device cannot reach another disk.
struct HeldImageRelease: ImageReleasing {
    private static let eject: UInt = 0x2000_6415 // DKIOCEJECT, a macro that Swift cannot import

    let state: MountStateReading
    /// Not through Disk Arbitration: a slow program that listens there would delay every image.
    var unmountVolume: @Sendable (String, Int32) -> Int32 = { unmount($0, $1) }

    /// The error number, or 0.
    static func unmount(_ mountPoint: String, _ flags: Int32) -> Int32 {
        Darwin.unmount(mountPoint, flags) == 0 ? 0 : errno
    }

    func plan(_ attachment: DiskImageAttachment, device: String, at mountPoint: String?, force: Bool) -> String {
        mountPoint.map { "release image at \($0.shellQuoted)" } ?? "release attached image \(attachment.imagePath.shellQuoted)"
    }

    /// macOS may be taking a dead image down at the same time and then waits for our handle.
    /// So a busy image is let go here, and the next try checks everything again.
    func attempt(_ attachment: DiskImageAttachment, device: String, at _: String?, force: Bool) throws -> ImageReleaseAttempt {
        try PowerWindow.check()
        guard let image = hold(device) else {
            let reason = "cannot open \(device): \(String(cString: strerror(errno)))"
            let isAttached = try state.attachments().attachments(of: attachment.imagePath).contains { $0.devices.contains(device) }
            return ImageReleaseAttempt(refusal: isAttached ? reason : nil)
        }
        defer { close(image) }
        guard let current = try state.attachments().attachments(of: attachment.imagePath)
            .first(where: { $0.devices.contains(device) }) else {
            return ImageReleaseAttempt() // It went away by itself. The number may belong to another disk now.
        }
        // An APFS volume sits on a second disk with its own number.
        var others: [Int32] = []
        defer { others.forEach { close($0) } }
        for other in current.devices where other != device && DiskImageAttachment.isWholeDisk(other) {
            guard let held = hold(other) else { return ImageReleaseAttempt(refusal: "cannot open \(other): \(String(cString: strerror(errno)))") }
            others.append(held)
        }
        var result = ImageReleaseAttempt(unmounted: !force && !current.mountPoints.isEmpty)
        for mountPoint in current.mountPoints {
            let code = unmountVolume(mountPoint, force ? MNT_FORCE : 0)
            guard try code == 0 || state.mounts().entry(at: mountPoint) == nil else {
                return ImageReleaseAttempt(refusal: "cannot unmount \(mountPoint): \(String(cString: strerror(code)))")
            }
            if code != 0 { result.unmounted = false }
        }
        others.forEach { close($0) }
        others = []

        try PowerWindow.check()
        if ioctl(image, Self.eject) == 0 {
            result.ejected = true
        } else if errno != ENXIO, errno != ENODEV {
            result.refusal = "cannot eject \(device): \(String(cString: strerror(errno)))"
        }
        return result
    }

    /// Nil, with errno, when the device is going away or busy.
    private func hold(_ device: String) -> Int32? {
        let descriptor = open(device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk"), O_RDONLY | O_CLOEXEC)
        return descriptor < 0 ? nil : descriptor
    }
}

/// For injected runners, where no device exists.
struct CommandImageRelease: ImageReleasing {
    let runner: CommandRunning
    let images: DiskImageTool

    func plan(_: DiskImageAttachment, device: String, at mountPoint: String?, force: Bool) -> String {
        images.ejectCommand(target: mountPoint ?? device, force: force).map(\.shellQuoted).joined(separator: " ")
    }

    func attempt(_: DiskImageAttachment, device: String, at mountPoint: String?, force: Bool) throws -> ImageReleaseAttempt {
        let command = images.ejectCommand(target: mountPoint ?? device, force: force)
        let result = try runner.run(command[0], arguments: Array(command.dropFirst()), environment: [:], timeoutSeconds: 300)
        guard !result.succeeded else { return ImageReleaseAttempt(unmounted: !force && mountPoint != nil, ejected: true) }
        let detail = (result.stderr + "\n" + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        return ImageReleaseAttempt(refusal: detail.isEmpty ? "command failed: \(command.joined(separator: " "))" : detail)
    }
}

enum ImageReleaseFactory {
    static func matching(_ runner: CommandRunning, state: MountStateReading, images: DiskImageTool) -> ImageReleasing {
        runner is SystemCommandRunner
            ? HeldImageRelease(state: state)
            : CommandImageRelease(runner: runner, images: images)
    }
}
