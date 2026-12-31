import Foundation

extension MountActions {
    /// Saves the images that stay mounted every second while `work` runs. The agent cannot do that,
    /// because this process has the lock, and a compact or a large copy can take hours.
    /// `work` may not close an image: macOS refuses that while a save has its volume open.
    func savingOthers<T>(_ config: StorageConfig, _ work: () throws -> T) rethrows -> T {
        let queue = DispatchQueue(label: "io.github.rudironsoni.macos-offload.saving-others", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let flusher = MountFlusher(state: state, syncer: syncer)
        timer.schedule(deadline: .now() + saveInterval)
        timer.setEventHandler { [saveInterval, weak timer] in
            // A failure is no reason to stop the work. The agent reports it when it has the lock again.
            _ = try? flusher.flush(config: config)
            timer?.schedule(deadline: .now() + saveInterval)
        }
        timer.resume()
        defer {
            timer.cancel()
            // Waits for a save that is still running.
            queue.sync {}
        }
        return try work()
    }
}
