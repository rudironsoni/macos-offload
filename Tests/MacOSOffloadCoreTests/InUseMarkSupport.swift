@testable import MacOSOffloadCore

extension LiveState {
    /// What a clean eject leaves. `detach` alone is a disk that went away.
    func close(_ mount: ManagedMount) {
        detach(mount)
        InUseMark.clear(on: mount.imagePath)
    }
}
