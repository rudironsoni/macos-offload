import Darwin
import Foundation
import Testing
@testable import MacOSOffloadCore

@Test func aLifecycleLockStaysHeldUntilItIsReleased() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    func isFree() -> Bool {
        (try? MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 0) {}) != nil
    }
    let lock = LifecycleLock(config: config)
    #expect(isFree())
    try lock.acquire(timeoutSeconds: 0)
    try lock.run { #expect(MountLifecycleFiles.hasLock) }
    #expect(!MountLifecycleFiles.hasLock)
    #expect(!isFree(), "the lock went with the closure")

    let error = #expect(throws: CommandError.self) { try LifecycleLock(config: config).acquire(timeoutSeconds: 0) }
    #expect(error?.exitCode == 75)
    // A second try of the holder would wait for itself.
    let again = #expect(throws: CommandError.self) { try lock.acquire(timeoutSeconds: 0) }
    #expect(again?.message.contains("already holds") == true)
    #expect(!isFree())

    lock.release()
    lock.release()
    #expect(isFree())
    try lock.acquire(timeoutSeconds: 0, shared: true)
    #expect(!isFree())
    try LifecycleLock(config: config).acquire(timeoutSeconds: 0, shared: true)
    lock.release()
    #expect(isFree())
}

/// `lock` is a local value here. An error on the way must not keep it.
@Test func aForgottenLifecycleLockIsFree() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    try { try LifecycleLock(config: config).acquire(timeoutSeconds: 0) }()
    try MountLifecycleFiles.withLock(config: config, fileManager: .default, timeoutSeconds: 0) {}
}

/// A child process that another thread starts has a copy of the descriptor until its exec. A copy
/// in this process does the same. Closing ours is then not enough.
@Test(arguments: ["released", "refused in sleep"])
func aCopyOfTheDescriptorDoesNotKeepTheLock(_ reason: String) throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let copies = LockedBox<[Int32]>([])
    defer { copies.value.forEach { close($0) } }
    let copy: @Sendable () -> Void = {
        var lockFile = stat()
        guard lstat(config.mountLockPath, &lockFile) == 0 else { return }
        for descriptor in Int32(0)..<getdtablesize() {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_ino == lockFile.st_ino, info.st_dev == lockFile.st_dev else { continue }
            copies.update { $0.append(dup(descriptor)) }
            return
        }
    }
    let lock = LifecycleLock(config: config)
    if reason == "released" {
        try lock.acquire(timeoutSeconds: 0)
        copy()
        lock.release()
    } else {
        // The lock is taken, and then the Mac goes to sleep.
        let window = PowerWindow(deadline: nil) { copy(); return false }
        PowerWindow.$current.withValue(window) {
            #expect(throws: CommandError.self) { try lock.acquire(timeoutSeconds: 0) }
        }
    }
    try #require(copies.value.count == 1)
    try LifecycleLock(config: config).acquire(timeoutSeconds: 0)
}

/// Another process: a lock on a descriptor of its own, and what its process writes into the file.
/// The descriptor never changes, and flock is safe from every thread.
final class OtherHolder: Sendable {
    private let descriptor: Int32

    init(_ config: StorageConfig, shared: Bool = false, note: String = "") throws {
        try FileManager.default.createDirectory(atPath: config.applicationSupportDirectory, withIntermediateDirectories: true)
        descriptor = open(config.mountLockPath, O_CREAT | O_RDWR, 0o600)
        try #require(flock(descriptor, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0)
        ftruncate(descriptor, 0)
        pwrite(descriptor, note, note.utf8.count, 0)
    }

    func release() { flock(descriptor, LOCK_UN) }
    deinit { close(descriptor) }
}

@Test func aLongWaitForTheLockSaysOnceWhoHasIt() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    let said = LockedBox<[String]>([])
    func wait(_ seconds: TimeInterval) {
        LifecycleLock.$say.withValue({ line in said.update { $0.append(line) } }) {
            LifecycleLock.$patience.withValue(0.2) {
                #expect(throws: CommandError.self) { try LifecycleLock(config: config).acquire(timeoutSeconds: seconds) }
            }
        }
    }
    let holder = try OtherHolder(config, note: "\(getpid()) macos-offload mounts repair")
    wait(0.1)
    #expect(said.value.isEmpty)
    wait(0.6)
    #expect(said.value == ["Waiting for macos-offload mounts repair (PID \(getpid())) to finish..."])
    holder.release()

    // Its process ended without a word, so the note says nothing about who has the lock now.
    said.update { $0 = [] }
    let next = try OtherHolder(config, note: "999999 macos-offload mounts repair")
    wait(0.6)
    #expect(said.value == ["Waiting for another macos-offload operation to finish..."])
    next.release()
}

@Test func theLockNamesItsHolderWithoutArguments() throws {
    let config = StorageConfig(root: try engineTemporaryDirectory(), home: try engineTemporaryDirectory())
    #expect(LifecycleLock.name(["/opt/bin/macos-offload", "mounts", "repair", "--root", "/Volumes/Private"]) == "macos-offload mounts repair")
    #expect(LifecycleLock.name(["/opt/bin/macos-offload", "eject", "/Volumes/Private"]) == "macos-offload eject")
    let lock = LifecycleLock(config: config)
    try lock.acquire()
    #expect(try String(contentsOfFile: config.mountLockPath, encoding: .utf8).hasPrefix("\(getpid()) "))
    #expect(LifecycleLock.isHeldHere(config))
    lock.release()
    #expect(try String(contentsOfFile: config.mountLockPath, encoding: .utf8).isEmpty)
    #expect(!LifecycleLock.isHeldHere(config))
    let other = try OtherHolder(config)
    #expect(!LifecycleLock.isHeldHere(config))
    other.release()
}
