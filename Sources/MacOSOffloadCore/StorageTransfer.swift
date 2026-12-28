import Darwin
import Foundation

public enum LocalDataPolicy: Sendable {
    case requireChoice, migrate, backupOnly
}

enum StorageTransfer {
    static var fm: FileManager { .default }
    // APFS volume services own these directories at the volume root only.
    static let metadata: Set<String> = [".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"]

    static func info(_ path: String) throws -> stat? {
        var result = stat()
        if lstat(path, &result) == 0 { return result }
        if errno == ENOENT { return nil }
        throw CommandError("cannot inspect \(path): \(String(cString: strerror(errno)))")
    }

    static func checkPath(_ path: String, below base: String) throws {
        guard PathMatching.isDescendant(path, of: base) else { throw CommandError("unexpected path: \(path)") }
        var current = path
        while !PathMatching.same(current, base) {
            if let node = try info(current), node.st_mode & S_IFMT != S_IFDIR {
                throw CommandError("expected a directory, refusing a file or symlink: \(current)", exitCode: 78)
            }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    static func excludeFromBackup(_ path: String) throws {
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        let saved = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard saved.isExcludedFromBackup == true else { throw CommandError("backup exclusion was not set") }
    }

    static func requireIdle(_ runner: CommandRunning) throws {
        let preparation = EjectPreparation(runner: runner)
        // Give concurrent short queries (including xcodebuild -version) time to exit.
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while true {
            var building = false
            for process in try preparation.processes() where process.uid == getuid() {
                let name = (process.path as NSString).lastPathComponent
                if name == "xcodebuild", ProcessInfo.processInfo.systemUptime < deadline {
                    building = true
                } else if ["Xcode", "Simulator", "launchd_sim", "xcodebuild"].contains(name) {
                    throw CommandError("close Xcode and Simulator and shut down booted simulators before moving data (\(name), pid \(process.pid))", exitCode: 75)
                }
            }
            if !building { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    static func checkFilesystem(_ name: String) throws {
        guard name.lowercased() == "apfs" else { throw CommandError("storage must be APFS, found \(name)", exitCode: 78) }
    }

    static func checkAPFS(_ path: String) throws {
        var disk = statfs()
        guard statfs(path, &disk) == 0 else { throw CommandError("cannot inspect filesystem at \(path)") }
        try checkFilesystem(withUnsafeBytes(of: disk.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
    }

    static func checkSpace(needed: Int64, available: Int64, path: String) throws {
        guard available >= needed else {
            throw CommandError("insufficient free space at \(path): need \(needed) bytes, have \(available)", exitCode: 73)
        }
    }

    static func entries(_ path: String, image: Bool = false) throws -> Set<String> {
        guard let node = try info(path), node.st_mode & S_IFMT == S_IFDIR else {
            throw CommandError("expected directory at \(path)")
        }
        let names = Set(try fm.contentsOfDirectory(atPath: path))
        return image ? names.subtracting(metadata) : names
    }

    /// Sockets and pipes connect running programs. They hold no data and cannot be copied.
    static func holdsNoData(_ path: String) throws -> Bool {
        guard let type = try info(path).map({ $0.st_mode & S_IFMT }) else { return false }
        return type == S_IFSOCK || type == S_IFIFO
    }

    private static func dataEntries(_ path: String, image: Bool) throws -> Set<String> {
        try entries(path, image: image).filter { try !holdsNoData(path + "/" + $0) }
    }

    /// The space a copy needs, and the paths below `path` that `copy` leaves out.
    static func measure(_ path: String, image: Bool = false) throws -> (bytes: Int64, skipped: [String]) {
        var total: Int64 = 4096
        var skipped: [String] = []
        for name in try entries(path, image: image) {
            let file = path + "/" + name
            guard let node = try info(file) else { throw CommandError("file disappeared: \(file)") }
            switch node.st_mode & S_IFMT {
            case S_IFDIR:
                let inner = try measure(file)
                total += inner.bytes
                skipped += inner.skipped.map { name + "/" + $0 }
            case S_IFLNK, S_IFREG: total += max(4096, isSparse(node) ? Int64(node.st_blocks) * 512 : node.st_size)
            case S_IFSOCK, S_IFIFO: skipped.append(name)
            default: throw CommandError("unsupported special file: \(file)")
            }
        }
        return (total, skipped.sorted())
    }

    static func skipNote(_ skipped: [String], in name: String) -> [String] {
        skipped.isEmpty ? [] : ["Skip in \(name) (sockets and pipes hold no data): \(skipped.joined(separator: ", "))"]
    }

    /// For copies that must be complete, such as an app bundle.
    static func bytes(_ path: String) throws -> Int64 {
        let size = try measure(path)
        if let special = size.skipped.first { throw CommandError("unsupported special file: \(path)/\(special)") }
        return size.bytes
    }

    /// Mostly empty, like the disk of a virtual machine. A compressed file also uses few blocks.
    private static func isSparse(_ node: stat) -> Bool {
        node.st_mode & S_IFMT == S_IFREG && node.st_flags & UInt32(UF_COMPRESSED) == 0 && Int64(node.st_blocks) * 512 < node.st_size
    }

    private final class CopyDelegate: NSObject, FileManagerDelegate {
        var failure: CommandError?

        func fileManager(_ fileManager: FileManager, shouldCopyItemAtPath source: String, toPath destination: String) -> Bool {
            guard failure == nil else { return false }
            // An unreadable item is not skipped: the copy itself reports the error.
            guard (try? holdsNoData(source)) != true else { return false }
            guard let node = try? info(source), isSparse(node) else { return true }
            // FileManager fills the holes of a file that goes to another volume.
            let flags = COPYFILE_ALL | COPYFILE_DATA_SPARSE | COPYFILE_EXCL | COPYFILE_NOFOLLOW
            if copyfile(source, destination, nil, copyfile_flags_t(flags)) != 0 {
                failure = CommandError("cannot copy \(source): \(String(cString: strerror(errno)))")
            }
            return false
        }
    }

    static func copy(_ source: String, to destination: String, fromImage: Bool = false, intoImage: Bool = false) throws {
        let names = try dataEntries(source, image: fromImage)
        guard try entries(destination, image: intoImage).isEmpty,
              !intoImage || names.isDisjoint(with: metadata) else {
            throw CommandError("refusing to merge or overwrite data at \(destination)", exitCode: 78)
        }
        guard let sourceMode = try info(source)?.st_mode else { throw CommandError("missing source: \(source)") }
        let copier = FileManager()
        let delegate = CopyDelegate()
        copier.delegate = delegate
        // The root itself is not copied by copyItem. Restrict access during the copy.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination)
        for name in names {
            try copier.copyItem(atPath: source + "/" + name, toPath: destination + "/" + name)
            if let failure = delegate.failure { throw failure }
        }
        try fm.setAttributes([.posixPermissions: Int(sourceMode & 0o777)], ofItemAtPath: destination)
        try verify(source, destination, fromImage: fromImage, intoImage: intoImage)
    }

    // Compare every filename, type, link target and regular file byte without following links.
    // Sockets and pipes are left out on both sides, as in `copy`.
    static func verify(_ source: String, _ destination: String, fromImage: Bool = false, intoImage: Bool = false) throws {
        let names = try dataEntries(source, image: fromImage)
        guard try dataEntries(destination, image: intoImage) == names,
              let a = try info(source), let b = try info(destination), a.st_mode & 0o777 == b.st_mode & 0o777 else {
            throw CommandError("directory verification failed: \(destination)")
        }
        for name in names {
            let left = source + "/" + name
            let right = destination + "/" + name
            let failure = CommandError("copy verification failed: \(right)")
            guard let a = try info(left), let b = try info(right), a.st_mode == b.st_mode else { throw failure }
            switch a.st_mode & S_IFMT {
            case S_IFDIR: try verify(left, right)
            case S_IFLNK:
                guard try fm.destinationOfSymbolicLink(atPath: left) == fm.destinationOfSymbolicLink(atPath: right) else { throw failure }
            case S_IFREG:
                guard try sameContents(left, a, right, b) else { throw failure }
            default: throw failure
            }
        }
    }

    /// Every byte, except where both files have a hole. A virtual disk can be 100 GB of nothing.
    private static func sameContents(_ left: String, _ a: stat, _ right: String, _ b: stat) throws -> Bool {
        guard a.st_size == b.st_size else { return false }
        guard isSparse(a), isSparse(b) else { return fm.contentsEqual(atPath: left, andPath: right) }
        let files = try [left, right].map { try FileHandle(forReadingFrom: URL(fileURLWithPath: $0)) }
        defer { files.forEach { try? $0.close() } }
        /// Where the next data is, or the end of the file. Without an answer, right here.
        func nextData(_ file: FileHandle, _ offset: Int64) -> Int64 {
            let found = lseek(file.fileDescriptor, offset, SEEK_DATA)
            return found >= 0 ? found : errno == ENXIO ? a.st_size : offset
        }
        var offset: Int64 = 0
        while true {
            offset = min(nextData(files[0], offset), nextData(files[1], offset))
            guard offset < a.st_size else { return true }
            let length: Int? = try autoreleasepool {
                let parts = try files.map { file -> Data? in
                    try file.seek(toOffset: UInt64(offset))
                    return try file.read(upToCount: 1 << 20)
                }
                guard let first = parts[0], !first.isEmpty, first == parts[1] else { return nil }
                return first.count
            }
            guard let length else { return false }
            offset += Int64(length)
        }
    }

    /// Whether `original` also holds everything in `copy`, so that nothing is lost without it.
    /// An `unfinished` copy may hold the start of a file. Permissions are not compared.
    /// Extended attributes are, because some files keep their data there.
    static func isContained(_ copy: String, in original: String, unfinished: Bool = false, image: Bool = false) throws -> Bool {
        for name in try dataEntries(copy, image: image) {
            let left = copy + "/" + name
            let right = original + "/" + name
            guard let a = try info(left), let b = try info(right), a.st_mode & S_IFMT == b.st_mode & S_IFMT,
                  try attributesAreContained(left, in: right, unfinished: unfinished) else { return false }
            let same: Bool
            switch a.st_mode & S_IFMT {
            case S_IFDIR: same = try isContained(left, in: right, unfinished: unfinished)
            case S_IFLNK: same = try fm.destinationOfSymbolicLink(atPath: left) == fm.destinationOfSymbolicLink(atPath: right)
            case S_IFREG:
                same = a.st_size == b.st_size ? try sameContents(left, a, right, b)
                    : try unfinished && a.st_size < b.st_size && isStart(left, of: right)
            default: same = false
            }
            guard same else { return false }
        }
        return true
    }

    private static func isStart(_ part: String, of whole: String) throws -> Bool {
        let a = try FileHandle(forReadingFrom: URL(fileURLWithPath: part))
        let b = try FileHandle(forReadingFrom: URL(fileURLWithPath: whole))
        defer { try? a.close(); try? b.close() }
        while true {
            // Free every piece at once. These files can be larger than the memory.
            let same: Bool? = try autoreleasepool {
                guard let chunk = try a.read(upToCount: 1 << 20), !chunk.isEmpty else { return nil }
                return try b.read(upToCount: chunk.count) == chunk
            }
            guard let same else { return true }
            guard same else { return false }
        }
    }

    private static func attributesAreContained(_ copy: String, in original: String, unfinished: Bool) throws -> Bool {
        func failure() -> CommandError { CommandError("cannot read extended attributes of \(copy): \(String(cString: strerror(errno)))") }
        func value(_ path: String, _ name: String) -> Data? {
            let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { return nil }
            var data = Data(count: size)
            let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
            return read == size ? data : nil
        }
        let size = listxattr(copy, nil, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { throw failure() }
        guard size > 0 else { return true }
        var list = [UInt8](repeating: 0, count: size)
        guard list.withUnsafeMutableBytes({ listxattr(copy, $0.baseAddress, size, XATTR_NOFOLLOW) }) == size else { throw failure() }
        // macOS sets these itself, and gives every copy its own quarantine value.
        let system = ["com.apple.provenance", "com.apple.macl", "com.apple.quarantine"]
        for name in list.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) where !system.contains(name) {
            guard let mine = value(copy, name) else { throw failure() }
            guard let theirs = value(original, name),
                  mine == theirs || unfinished && name == XATTR_RESOURCEFORK_NAME && theirs.starts(with: mine) else { return false }
        }
        return true
    }

    /// Remove a copy this tool made, including folders without write permission and locked
    /// files. Links are removed, never followed. A folder on another volume stops it.
    static func removeTree(_ path: String, using files: FileManager = fm) throws {
        guard let root = try info(path) else { return }
        if (try? files.removeItem(atPath: path)) != nil { return }
        func unlock(_ path: String) throws {
            guard let node = try info(path) else { return }
            guard node.st_dev == root.st_dev else { throw CommandError("another volume is mounted at \(path)") }
            let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
            if node.st_mode & S_IFMT != S_IFDIR, node.st_nlink > 1 { return try unlinkShared(path, node, locks: locks) }
            if node.st_flags & locks != 0 { _ = lchflags(path, node.st_flags & ~locks) }
            if let none = acl_init(0) {
                _ = acl_set_link_np(path, ACL_TYPE_EXTENDED, none)
                acl_free(UnsafeMutableRawPointer(none))
            }
            guard node.st_mode & S_IFMT == S_IFDIR else { return }
            _ = fchmodat(AT_FDCWD, path, node.st_mode & 0o7777 | S_IRWXU, AT_SYMLINK_NOFOLLOW)
            for name in try fm.contentsOfDirectory(atPath: path) { try unlock(path + "/" + name) }
        }
        try unlock(path)
        try files.removeItem(atPath: path)
    }

    /// The same file has another name, maybe outside the tree. Give it its locks back.
    private static func unlinkShared(_ path: String, _ node: stat, locks: UInt32) throws {
        let access = acl_get_link_np(path, ACL_TYPE_EXTENDED)
        defer { if let access { acl_free(UnsafeMutableRawPointer(access)) } }
        guard node.st_flags & locks != 0 || access != nil else { return }
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0, let none = acl_init(0) else {
            if file >= 0 { close(file) }
            throw CommandError("cannot unlock \(path), which has another name elsewhere")
        }
        defer { acl_free(UnsafeMutableRawPointer(none)); close(file) }
        _ = fchflags(file, node.st_flags & ~locks)
        if access != nil { _ = acl_set_fd_np(file, none, ACL_TYPE_EXTENDED) }
        let removed = unlink(path) == 0
        let reason = errno
        if let access { _ = acl_set_fd_np(file, access, ACL_TYPE_EXTENDED) }
        _ = fchflags(file, node.st_flags)
        guard removed else { throw CommandError("cannot remove \(path): \(String(cString: strerror(reason)))") }
    }

    static func renameExclusive(_ source: String, _ target: String) throws {
        func move() -> Int32 { renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 ? 0 : errno }
        var failure = move()
        if failure == EACCES { failure = whileWritable(source, move) ?? failure }
        guard failure == 0 else {
            throw CommandError("cannot move \(source) to \(target) without overwriting: \(String(cString: strerror(failure)))")
        }
    }

    /// macOS can refuse to move a folder that its owner cannot write: macOS 15 even within one
    /// parent. Let the owner write during the move. Nil if that is not what stops it.
    private static func whileWritable(_ folder: String, _ move: () -> Int32) -> Int32? {
        // The descriptor follows the folder to its new place.
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var node = stat()
        guard fstat(descriptor, &node) == 0, node.st_mode & S_IWUSR == 0,
              fchmod(descriptor, node.st_mode & 0o7777 | S_IWUSR) == 0 else { return nil }
        defer { _ = fchmod(descriptor, node.st_mode & 0o7777) }
        return move()
    }

    static func publish(_ source: String, at target: String) throws {
        // rmdir only accepts an empty directory. A writer racing the rename wins.
        guard rmdir(target) == 0 || errno == ENOENT else {
            throw CommandError("refusing to replace occupied or busy folder \(target). Staged copy: \(source)")
        }
        try renameExclusive(source, target)
    }
}
