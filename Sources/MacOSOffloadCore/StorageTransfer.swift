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

    static func bytes(_ path: String, image: Bool = false) throws -> Int64 {
        var total: Int64 = 4096
        for name in try entries(path, image: image) {
            let file = path + "/" + name
            guard let node = try info(file) else { throw CommandError("file disappeared: \(file)") }
            switch node.st_mode & S_IFMT {
            case S_IFDIR: total += try bytes(file)
            case S_IFLNK, S_IFREG: total += max(4096, node.st_size)
            default: throw CommandError("unsupported special file: \(file)")
            }
        }
        return total
    }

    static func copy(_ source: String, to destination: String, fromImage: Bool = false, intoImage: Bool = false) throws {
        let names = try entries(source, image: fromImage)
        guard try entries(destination, image: intoImage).isEmpty,
              !intoImage || names.isDisjoint(with: metadata) else {
            throw CommandError("refusing to merge or overwrite data at \(destination)", exitCode: 78)
        }
        guard let sourceMode = try info(source)?.st_mode else { throw CommandError("missing source: \(source)") }
        // The root itself is not copied by copyItem. Restrict access during the copy.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination)
        for name in names {
            try fm.copyItem(atPath: source + "/" + name, toPath: destination + "/" + name)
        }
        try fm.setAttributes([.posixPermissions: Int(sourceMode & 0o777)], ofItemAtPath: destination)
        try verify(source, destination, fromImage: fromImage, intoImage: intoImage)
    }

    // Compare every filename, type, link target and regular file byte without following links.
    static func verify(_ source: String, _ destination: String, fromImage: Bool = false, intoImage: Bool = false) throws {
        let names = try entries(source, image: fromImage)
        guard try entries(destination, image: intoImage) == names,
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
                guard a.st_size == b.st_size, fm.contentsEqual(atPath: left, andPath: right) else { throw failure }
            default: throw failure
            }
        }
    }

    static func renameExclusive(_ source: String, _ target: String) throws {
        guard renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 else {
            throw CommandError("cannot move \(source) to \(target) without overwriting: \(String(cString: strerror(errno)))")
        }
    }

    static func publish(_ source: String, at target: String) throws {
        // rmdir only accepts an empty directory. A writer racing the rename wins.
        guard rmdir(target) == 0 || errno == ENOENT else {
            throw CommandError("refusing to replace occupied or busy folder \(target). Staged copy: \(source)")
        }
        try renameExclusive(source, target)
    }
}
