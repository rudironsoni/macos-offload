import Darwin
import Foundation

/// Releases an attached image that nobody should use any more.
protocol ImageReleasing {
    func plan(_ attachment: DiskImageAttachment, device: String, force: Bool) -> String
    func release(_ attachment: DiskImageAttachment, device: String, force: Bool) throws
}

/// macOS gives a freed disk number to the next disk that is connected. An SSD that comes back
/// can so get the number of an image that its unplug left behind, and `diskutil eject` would then
/// eject the SSD: it looks the number up long after our check. While a device is open, macOS
/// does not reuse its number, and an eject through the open device cannot reach another disk.
struct HeldImageRelease: ImageReleasing {
    private static let eject: UInt = 0x2000_6415 // DKIOCEJECT, a macro that Swift cannot import

    let runner: CommandRunning
    let state: MountStateReading
    var timeout: TimeInterval = 5

    func plan(_ attachment: DiskImageAttachment, device: String, force: Bool) -> String {
        "release attached image \(attachment.imagePath.shellQuoted)"
    }

    func release(_ attachment: DiskImageAttachment, device: String, force: Bool) throws {
        // macOS may be taking a dead image down at the same time and then waits for our handle.
        // So a busy image is let go and checked again from the start.
        let deadline = Date() + timeout
        while let refusal = try attempt(attachment, device: device, force: force) {
            guard Date() < deadline else { throw CommandError("cannot eject \(device): \(refusal)", exitCode: 75) }
            usleep(200_000)
        }
    }

    /// Nil when the image is released, else why macOS did not let go of it.
    private func attempt(_ attachment: DiskImageAttachment, device: String, force: Bool) throws -> String? {
        let busy = "it is busy"
        try PowerWindow.check()
        guard let image = try hold(device) else {
            let isAttached = try state.attachments().attachments(of: attachment.imagePath).contains { $0.devices.contains(device) }
            return isAttached ? busy : nil
        }
        defer { close(image) }
        guard let current = try state.attachments().attachments(of: attachment.imagePath)
            .first(where: { $0.devices.contains(device) }) else {
            return nil // It went away by itself. The number may belong to another disk now.
        }
        // An APFS volume sits on a second disk with its own number.
        var others: [Int32] = []
        defer { others.forEach { close($0) } }
        for other in current.devices where other != device && DiskImageAttachment.isWholeDisk(other) {
            guard let held = try hold(other) else { return busy }
            others.append(held)
        }
        for mountPoint in current.mountPoints {
            let result = try runner.run("/usr/sbin/diskutil", arguments: ["unmount"] + (force ? ["force"] : []) + [mountPoint],
                                        environment: [:], timeoutSeconds: 60)
            guard try result.succeeded || state.mounts().entry(at: mountPoint) == nil else {
                let text = result.stderr.isEmpty ? result.stdout : result.stderr
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        others.forEach { close($0) }
        others = []

        try PowerWindow.check()
        guard ioctl(image, Self.eject) != 0 else { return nil }
        let code = errno
        if code == EBUSY { return busy }
        guard code == ENXIO || code == ENODEV else {
            throw CommandError("cannot eject \(device): \(String(cString: strerror(code)))", exitCode: 75)
        }
        return nil
    }

    /// Nil when the device is going away or busy.
    private func hold(_ device: String) throws -> Int32? {
        let raw = device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        let descriptor = open(raw, O_RDONLY | O_CLOEXEC)
        if descriptor >= 0 { return descriptor }
        let code = errno
        guard [ENOENT, ENXIO, ENODEV, EBUSY].contains(code) else {
            throw CommandError("cannot open \(device): \(String(cString: strerror(code)))", exitCode: 75)
        }
        return nil
    }
}

/// For injected runners, where no device exists.
struct CommandImageRelease: ImageReleasing {
    let runner: CommandRunning
    let images: DiskImageTool

    func plan(_ attachment: DiskImageAttachment, device: String, force: Bool) -> String {
        images.ejectCommand(target: device, force: force).map(\.shellQuoted).joined(separator: " ")
    }

    func release(_ attachment: DiskImageAttachment, device: String, force: Bool) throws {
        let command = images.ejectCommand(target: device, force: force)
        let result = try runner.run(command[0], arguments: Array(command.dropFirst()), environment: [:], timeoutSeconds: 300)
        guard result.succeeded else {
            throw CommandError("command failed: \(command.joined(separator: " "))\n\(result.stderr)", exitCode: 70)
        }
    }
}

enum ImageReleaseFactory {
    static func matching(_ runner: CommandRunning, state: MountStateReading, images: DiskImageTool) -> ImageReleasing {
        runner is SystemCommandRunner
            ? HeldImageRelease(runner: runner, state: state)
            : CommandImageRelease(runner: runner, images: images)
    }
}
