import Testing
@testable import MacOSOffloadCore

private let ssd = "disk9s1"

private extension AgentState {
    init(after events: [Event]) {
        self.init()
        for event in events { _ = next(event) }
    }

    var hold: Int? {
        if case .handedOver(_, let hold) = eject { return hold }
        return nil
    }

    var isReleasing: Bool { eject == .releasing(device: ssd) || eject == .finishing(device: ssd) }
}

@Test func anEjectEndsWithTheLossOfTheSSDOrWithTheLimit() {
    var state = AgentState()
    #expect(state.next(.requested(device: ssd)) == [.cancelMounts, .release])
    // An image that goes away is an event of its own. It must not start an attach.
    #expect(state.next(.diskChanged) == [])
    #expect(!state.mayMount)
    #expect(state.next(.closed) == [.approve, .startHold(1)])
    #expect(!state.mayMount)
    #expect(state.next(.pathLost(device: ssd)) == [.freeLock, .mount])
    #expect(state.mayMount)

    state = AgentState(after: [.requested(device: ssd), .closed])
    #expect(state.next(.holdEnded(1)) == [.freeLock, .report, .mount])
    #expect(state.next(.holdEnded(1)) == [], "exactly one reconcile")
}

@Test func aBlockerIsNamedAndEverythingIsUsableAgain() {
    var state = AgentState(after: [.requested(device: ssd)])
    #expect(state.next(.blocked) == [.freeLock, .refuse, .report, .mount])
    #expect(state.mayMount)
}

/// Mounting everything again after a slow close would make the next try start from zero.
@Test func aSlowCloseGoesOnAfterTheRefusalAndEjectsOnce() {
    var state = AgentState(after: [.requested(device: ssd)])
    #expect(state.next(.outOfTime) == [.refuse])
    #expect(state.next(.diskChanged) == [])
    #expect(state.next(.closed) == [.startHold(1), .ejectDisk(1)])
    // Our own request asks us too.
    #expect(state.next(.requested(device: ssd)) == [.approve, .startHold(2)])
    #expect(state.next(.holdEnded(1)) == [], "a newer request started the time again")
    #expect(state.next(.pathLost(device: ssd)) == [.freeLock, .mount])

    // Something is in the way after all.
    state = AgentState(after: [.requested(device: ssd), .outOfTime])
    #expect(state.next(.blocked) == [.freeLock, .report, .mount])
}

@Test func aSecondRequestWaitsForTheSameWork() {
    var state = AgentState(after: [.requested(device: ssd), .outOfTime])
    #expect(state.next(.requested(device: ssd)) == [])
    #expect(state.next(.closed) == [.approve, .startHold(1)], "macOS ejects it, so the agent does not")
}

/// The command that ejected the SSD gave up and mounted everything again.
@Test func imagesThatCameBackEndTheHold() {
    var state = AgentState(after: [.requested(device: ssd), .closed])
    #expect(state.next(.imagesReturned(1)) == [.freeLock, .mount])
    #expect(state.mayMount)
    #expect(state.next(.imagesReturned(1)) == [])
    #expect(state.next(.requested(device: ssd)) == [.cancelMounts, .release])
    #expect(state.next(.imagesReturned(1)) == [], "a release that runs is not touched")
    #expect(state.next(.closed) == [.approve, .startHold(2)])
    #expect(state.next(.imagesReturned(1)) == [], "a newer hold")
}

@Test func onlyTheHeldDiskEndsTheHold() {
    var state = AgentState(after: [.requested(device: ssd), .closed])
    #expect(state.next(.pathLost(device: "disk7s1")) == [])
    #expect(state.hold == 1)
}

@Test func aPullWhileImagesAreClosedNeverEjectsAnotherDisk() {
    var state = AgentState(after: [.requested(device: ssd), .outOfTime])
    #expect(state.next(.pathLost(device: ssd)) == [])
    #expect(state.next(.closed) == [.freeLock, .mount])
    state = AgentState(after: [.requested(device: ssd)])
    #expect(state.next(.pathLost(device: ssd)) == [])
    #expect(state.next(.closed) == [.approve, .freeLock, .mount])
}

@Test func theEndOfAnEjectNeverMountsDuringSleep() {
    var state = AgentState()
    #expect(state.next(.willSleep) == [.cancelMounts, .prepareSleep])
    #expect(state.next(.requested(device: ssd)) == [.cancelMounts, .release])
    #expect(state.next(.closed) == [.approve, .startHold(1)])
    #expect(state.next(.holdEnded(1)) == [.freeLock, .report])
    #expect(state.isMountDue)
    #expect(state.next(.hasPoweredOn) == [.mount])
    #expect(!state.isMountDue)
}

/// Sleep work flushes the SSD, and macOS refuses to eject a disk that is open.
@Test func sleepDoesNotTouchAnSSDThatIsHandedOver() {
    var state = AgentState(after: [.requested(device: ssd), .closed])
    #expect(state.next(.willSleep) == [.cancelMounts, .allowSleep])
    #expect(state.next(.hasPoweredOn) == [])
    #expect(state.hold == 1, "a wake never ends an eject")
    #expect(state.next(.pathLost(device: ssd)) == [.freeLock, .mount])
}

@Test func theRequestToStopFlushesOnceAndNeverDetaches() {
    var state = AgentState()
    #expect(state.next(.stop) == [.cancelMounts, .flushAndExit])
    #expect(state.next(.stop) == [])
    #expect(state.next(.diskChanged) == [])
    #expect(state.next(.requested(device: ssd)) == [.refuse])

    state = AgentState(after: [.requested(device: ssd), .closed])
    #expect(state.next(.stop) == [.cancelMounts, .exit])

    // A release that runs ends first.
    state = AgentState(after: [.requested(device: ssd)])
    #expect(state.next(.stop) == [.cancelMounts])
    #expect(state.next(.closed) == [.approve, .exit])
    state = AgentState(after: [.requested(device: ssd), .outOfTime, .stop])
    #expect(state.next(.blocked) == [.freeLock, .flushAndExit])
}

/// Every order of up to six events.
@Test func everyOrderOfEventsKeepsTheRules() {
    let events: [AgentState.Event] = [.willSleep, .hasPoweredOn, .requested(device: ssd), .closed, .blocked,
                                      .outOfTime, .pathLost(device: ssd), .holdEnded(1), .holdEnded(2), .imagesReturned(1), .stop, .diskChanged]
    var orders = 0
    var problems: [String] = []

    func walk(_ state: AgentState, waiting: Bool, holdsLock: Bool, history: [AgentState.Event]) {
        orders += 1
        guard history.count < 6 else { return }
        for event in events {
            var next = state
            let actions = next.next(event)
            let path = history + [event]
            func check(_ rule: Bool, _ name: String) {
                if !rule, problems.count < 10 { problems.append("\(name): \(path) -> \(actions)") }
            }
            let isRequest = event == .requested(device: ssd)
            // Requests come one after another, on one queue.
            if isRequest, waiting { continue }
            // The time of an answer ends only while one is due.
            if event == .outOfTime, !waiting { continue }

            check(!actions.contains(.mount) || next.mayMount, "a mount in a state that forbids it")
            check(!next.mayMount || (next.power == .awake && next.eject == .none && !next.isStopping), "may mount")
            let answers = actions.filter { $0 == .approve || $0 == .refuse }.count
            check(answers <= (waiting || isRequest ? 1 : 0), "more answers than requests")
            let isStillWaiting = (waiting || isRequest) && answers == 0
            check(!isStillWaiting || next.eject == .releasing(device: ssd), "nobody will answer")
            check(!actions.contains(.release) || (!state.isReleasing && !holdsLock), "two releases")
            check(!actions.contains(.ejectDisk(next.hold ?? 0)) || state.eject == .finishing(device: ssd), "eject by ourselves")
            let isHeld = (holdsLock || actions.contains(.release)) && !actions.contains(.freeLock)
            check(!actions.contains(.freeLock) || holdsLock, "freed a lock that nobody holds")
            check(isHeld == (next.eject != .none), "the lock belongs to an eject")
            check(!actions.contains(.prepareSleep) || next.hold == nil, "sleep work while handed over")
            check(!actions.contains(.flushAndExit) || next.hold == nil, "a flush while handed over")
            walk(next, waiting: isStillWaiting, holdsLock: isHeld, history: path)
        }
    }
    walk(AgentState(), waiting: false, holdsLock: false, history: [])
    #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    #expect(orders > 10_000)
}
