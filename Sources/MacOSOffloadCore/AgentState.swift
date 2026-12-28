/// What the agent may do now. Sleep and an eject of the SSD can come in any order, so they are two
/// values: the end of an eject never mounts during sleep, and a wake never ends an eject.
struct AgentState: Equatable, Sendable {
    enum Power: Sendable { case awake, asleep }

    enum Eject: Equatable, Sendable {
        case none
        /// macOS waits for an answer while the images are closed.
        case releasing(device: String)
        /// The time for the answer is over. The images are still being closed, and then the agent
        /// ejects the SSD itself.
        case finishing(device: String)
        /// No image is attached. Nothing may touch the SSD until it is gone.
        case handedOver(device: String, hold: Int)
    }

    enum Event: Equatable, Sendable {
        case willSleep, hasPoweredOn, diskChanged, stop
        case requested(device: String)
        /// The release ended: everything is closed, or something is in the way.
        case closed, blocked
        case outOfTime
        case pathLost(device: String)
        /// The SSD is still there: nobody ejected it in time, or our own eject was refused.
        case holdEnded(Int)
        /// Images of ours are attached again although we agreed, so this eject has failed.
        case imagesReturned(Int)
    }

    enum Action: Equatable, Sendable {
        case mount, cancelMounts
        case prepareSleep, allowSleep
        case release, approve, refuse
        case startHold(Int), ejectDisk(Int), freeLock
        /// Tell the user why the SSD stays, after macOS got its answer.
        case report
        /// The last flush, or no more than the end of what runs already.
        case flushAndExit, exit
    }

    private(set) var power = Power.awake
    private(set) var eject = Eject.none
    private(set) var isStopping = false
    private(set) var isMountDue = false

    /// The cable was pulled while the images were being closed.
    private var isGone = false
    private var holds = 0

    var mayMount: Bool { power == .awake && eject == .none && !isStopping }

    mutating func next(_ event: Event) -> [Action] {
        switch event {
        case .willSleep:
            power = .asleep
            if case .handedOver = eject { return [.cancelMounts, .allowSleep] }
            return [.cancelMounts, .prepareSleep]
        case .hasPoweredOn:
            power = .awake
            return mount()
        case .diskChanged:
            return mount()
        case .requested(let device):
            return request(device)
        case .closed:
            return close()
        case .blocked:
            return block()
        case .outOfTime:
            guard case .releasing(let device) = eject else { return [] }
            eject = .finishing(device: device)
            return [.refuse]
        case .pathLost(let device):
            switch eject {
            case .handedOver(device, _):
                return free() + mount()
            case .releasing(device), .finishing(device):
                isGone = true
                return []
            default:
                return mount()
            }
        case .holdEnded(let ended):
            guard case .handedOver(_, ended) = eject else { return [] }
            return free() + report() + mount()
        case .imagesReturned(let returned):
            guard case .handedOver(_, returned) = eject else { return [] }
            return free() + mount()
        case .stop:
            return stop()
        }
    }

    private mutating func request(_ device: String) -> [Action] {
        switch eject {
        case .none:
            guard !isStopping else { return [.refuse] }
            eject = .releasing(device: device)
            isGone = false
            return [.cancelMounts, .release]
        case .releasing:
            return []
        case .finishing(let device):
            eject = .releasing(device: device)
            return []
        case .handedOver(let device, _):
            return [.approve] + hold(device)
        }
    }

    private mutating func close() -> [Action] {
        switch eject {
        case .releasing(let device):
            if isGone, !isStopping { return [.approve] + free() + mount() }
            let start = hold(device)
            return [.approve] + (isStopping ? [.exit] : start)
        case .finishing(let device):
            if isGone, !isStopping { return free() + mount() }
            let start = hold(device)
            return isStopping ? [.exit] : start + [.ejectDisk(holds)]
        case .none, .handedOver:
            return []
        }
    }

    private mutating func block() -> [Action] {
        let answer: [Action]
        switch eject {
        case .releasing: answer = [.refuse]
        case .finishing: answer = []
        case .none, .handedOver: return []
        }
        let actions: [Action] = free() + answer
        return isStopping ? actions + [.flushAndExit] : actions + report() + mount()
    }

    private mutating func stop() -> [Action] {
        guard !isStopping else { return [] }
        isStopping = true
        switch eject {
        case .none: return [.cancelMounts, .flushAndExit]
        case .releasing, .finishing: return [.cancelMounts]
        case .handedOver: return [.cancelMounts, .exit]
        }
    }

    private mutating func hold(_ device: String) -> [Action] {
        holds += 1
        eject = .handedOver(device: device, hold: holds)
        return [.startHold(holds)]
    }

    private mutating func free() -> [Action] {
        eject = .none
        return [.freeLock]
    }

    private func report() -> [Action] { isGone || isStopping ? [] : [.report] }

    /// Now, or as soon as it is allowed.
    private mutating func mount() -> [Action] {
        isMountDue = !mayMount
        return mayMount ? [.mount] : []
    }
}
