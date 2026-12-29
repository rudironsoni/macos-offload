import Darwin
import Foundation

/// Says on the image itself that it is mounted. Only a clean close takes the mark away, so an image
/// that still has it was cut off, whoever looks and whatever happened to the process that mounted it.
enum InUseMark {
    private static let name = "io.github.rudironsoni.macos-offload.in-use"

    /// The mark names this start of the Mac. A shutdown leaves the mark on images that macOS closed
    /// itself, and a check of all of them at each login would only cost time.
    static let session: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }()

    /// Also true when nobody can read the mark. No answer is no proof that the image was closed.
    static func isLeft(on image: String) -> Bool { isMarked(image) ?? true }

    /// Only true for a mark that was read. Without that a mount has to write it.
    static func isSet(on image: String) -> Bool { isMarked(image) ?? false }

    /// Nil when nobody can read it.
    private static func isMarked(_ image: String) -> Bool? {
        var bytes = [UInt8](repeating: 0, count: 128)
        let size = getxattr(image, name, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { return errno == ENOATTR || errno == ENOENT ? false : nil }
        return String(decoding: bytes.prefix(size), as: UTF8.self) == session
    }

    /// On the drive before this returns. The disk can go away right after the mount.
    static func set(on image: String, session: String = session) throws {
        let folder = open(image, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw failure(image) }
        defer { close(folder) }
        guard fsetxattr(folder, name, session, session.utf8.count, 0, 0) == 0 else { throw failure(image) }
        guard fcntl(folder, F_FULLFSYNC) == 0 || fsync(folder) == 0 else { throw failure(image) }
    }

    /// A mark that stays costs one check too many, and nothing else.
    static func clear(on image: String) { _ = removexattr(image, name, XATTR_NOFOLLOW) }

    private static func failure(_ image: String) -> CommandError {
        CommandError("cannot mark \(image) as in use: \(String(cString: strerror(errno)))", exitCode: 74)
    }
}
