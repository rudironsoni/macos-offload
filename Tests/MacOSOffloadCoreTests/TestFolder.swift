import Foundation
@testable import MacOSOffloadCore

/// One folder for everything this test run writes, removed when the run ends. A volume that is
/// still mounted in it stops the removal.
let testFolder: String = {
    let path = NSTemporaryDirectory() + "mo-tests-\(getpid())/"
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    atexit {
        let mounts = (try? MountActions().state.mounts()) ?? []
        guard !mounts.contains(where: { $0.mountPoint.contains("/mo-tests-\(getpid())/") }) else { return }
        try? StorageTransfer.removeTree(testFolder)
    }
    return path
}()
