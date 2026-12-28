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
    #expect(throws: CommandError.self) { try lock.acquire(timeoutSeconds: 0) }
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
