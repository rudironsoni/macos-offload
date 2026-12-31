import Darwin
import Foundation

/// Says on the image itself that it is mounted. Only a clean close takes the mark away, so an image
/// that still has it was cut off, whoever looks and whatever happened to the process that mounted it.
/// A shutdown of the Mac leaves it too: nothing tells that apart from a crash, and one check at the
/// next login costs about a second for 100,000 files.
enum InUseMark {
    private static let name = "io.github.rudironsoni.macos-offload.in-use"

    /// Also true when nobody can read the mark. No answer is no proof that the image was closed.
    static func isLeft(on image: String) -> Bool {
        getxattr(image, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0 || (errno != ENOATTR && errno != ENOENT)
    }

    /// Only when it is really there. Without an answer the caller has to mark the image again.
    static func isSet(on image: String) -> Bool { getxattr(image, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0 }

    /// On the drive before this returns. The disk can go away right after the mount.
    static func set(on image: String) throws {
        let folder = open(image, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw failure(image) }
        defer { close(folder) }
        guard fsetxattr(folder, name, "1", 1, 0, 0) == 0 else { throw failure(image) }
        guard fcntl(folder, F_FULLFSYNC) == 0 || fsync(folder) == 0 else { throw failure(image) }
    }

    /// A mark that stays costs one check too many, and nothing else.
    static func clear(on image: String) { _ = removexattr(image, name, XATTR_NOFOLLOW) }

    private static func failure(_ image: String) -> CommandError {
        CommandError("cannot mark \(image) as in use: \(String(cString: strerror(errno)))", exitCode: 74)
    }
}
