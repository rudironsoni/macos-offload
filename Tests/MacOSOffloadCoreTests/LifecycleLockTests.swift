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
