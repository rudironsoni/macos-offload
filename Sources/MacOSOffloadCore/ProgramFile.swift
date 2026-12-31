import Darwin
import Foundation

/// The file of this program. `brew upgrade` replaces it, and the old agent runs on.
struct ProgramFile {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private let path: String
    private let own: Identity?
    private var candidate: Identity?

    init(_ path: String?) {
        self.path = path ?? ""
        own = Self.identity(self.path)
    }

    /// True when another program is there and was there at the last look too.
    mutating func isReplaced() -> Bool {
        let now = Self.identity(path)
        defer { candidate = now }
        guard let own, let now, now != own else { return false }
        return now == candidate
    }

    /// Follows links, because Homebrew changes only its link. Nil when it cannot run.
    private static func identity(_ path: String) -> Identity? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(path, X_OK) == 0 else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }
}
