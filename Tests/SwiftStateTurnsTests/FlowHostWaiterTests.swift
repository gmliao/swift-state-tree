import Foundation
// `@testable`: one case reads the core's journal of removed registrations.
@testable import SwiftStateTurns
import Testing

// D36 (#954 step 3b): a host's own barrier waiter next to a flow's. The engine used to release by
// key (or every key, at the end) and keep only the waits its records own, so a host waiter was
// taken out of the table and never answered. The host's payload is `FlowWait<Int>`: its own
// waiter holds `.host(1001)`; a flow's holds its instance, which only the engine can build.

final class HostWaiterFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled: Set<InputID> = []
    private var failure: String?
    private var onEvent: (@Sendable (String) -> Void)?

    /// A step's event for the test to reach by number ("wait ended #n").
    func event(_ name: String) { lock.withLock { onEvent }?(name) }
    func onEvent(_ hook: @escaping @Sendable (String) -> Void) { lock.withLock { onEvent = hook } }

    func cancel(_ caller: InputID) { lock.withLock { _ = cancelled.insert(caller) } }
    func isCancelled(_ caller: InputID) -> Bool { lock.withLock { cancelled.contains(caller) } }
    /// The land's failure: the end step's final check fails, so the end goes through `settle`.
    func fail(_ reason: String) { lock.withLock { failure = reason } }
    var landFailure: String? { lock.withLock { failure } }
}

private actor HostWaiterActor: TurnActor {
    let core: TurnCore<HostWaiterMachine>
    nonisolated let fixture: Fixture
    nonisolated let flags: HostWaiterFlags
    nonisolated let clock: TestClock

    init() {
        let fixture = Fixture()
        let flags = HostWaiterFlags()
        self.fixture = fixture
        self.flags = flags
        let clock = TestClock(fixture: fixture)
        self.clock = clock
        core = TurnCore(machine: HostWaiterMachine(), behavior: flags, queueLimit: 64, maxReleasesPerBatch: 16, clock: clock)
        core.onDiagnostic = { fixture.observe($0) }
        flags.onEvent { fixture.openCounted($0) }
    }

    @concurrent nonisolated func perform(_: Int) async -> HostWaiterMachine.Input? { nil }
    func flush(_: consuming [Int]) {}

    var registered: [FlowWait<Int>] { core.barrierPayloadsForTesting }
    var flowInstance: FlowInstanceID? { core.read { $0.flows.records.keys.first } }
    var log: [String] { core.read { $0.log } }
    var flowCaller: InputID? { core.read { $0.flows.records.first?.value.caller } }
    var lostWaits: Int { core.read { $0.flows.lostWaits } }
    var strayFlowWaits: Int { core.read { $0.flows.strayFlowWaits } }
    var flowsOnRecord: Int { core.read { $0.flows.records.count } }
    /// The removed registrations the core holds for the engine's lost-wait check.
    var journaledRemovals: Int { core.rt.barrierRemovals.count + core.rt.barrierRemovalsHeld.values.reduce(0) { $0 + $1.count } }
    /// The engine's exit log, a debug build's witness (empty in a release build).
    var exitLog: [String] {
        #if DEBUG
        core.read { $0.flows.exitLog }
        #else
        []
        #endif
    }
    var hostUnanswered: Bool { core.read { $0.host }.map(core.hasWaiterForTesting) ?? false }
    /// Whether `caller` still has its continuation: read before a bounded result read, so a
    /// dropped answer fails at once instead of at the hang bound.
    func holds(_ caller: InputID) -> Bool { core.hasWaiterForTesting(caller) }
}

/// Whether the engine's lost-wait check is compiled in (`FlowHost.endLostWaits`, debug builds).
#if DEBUG
private let lostWaitCheckIsBuilt = true
#else
private let lostWaitCheckIsBuilt = false
#endif

/// Where the engine takes waits: `flowRelease`, the caller's wake (the commit's key release), the
/// end's walk on the commit path, the end's walk on the settle path (the end step's final check
/// fails), and, as the control, the core's own `endAll`.
enum HostWaiterHazard: String, CaseIterable, Sendable {
    case flowRelease, wake, flowEnd, flowEndSettled, coreEnd

    var ends: Bool { self == .flowEnd || self == .flowEndSettled || self == .coreEnd }
}

@Suite("D36: the flow engine leaves a host's own barrier waiter alone", .timeLimit(.minutes(1)))
struct FlowHostWaiterTests {
    /// `hostKey` "k" is the flow's key; "h" is the host's own (the end's walks are key-blind, so
    /// the end cases must hold there too).
    @Test("each side gets its own outcome once: a host waiter survives the engine's take, and the flow gets the hazard's answer",
          arguments: HostWaiterHazard.allCases, ["k", "h"])
    func hostWaiter(_ hazard: HostWaiterHazard, hostKey: String) async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park(key: hostKey), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }
        let caller = try #require(await actor.flowCaller)

        switch hazard {
        case .flowRelease: await actor.send(.flowRelease)
        case .wake:
            actor.flags.cancel(caller)
            await actor.send(.wake(caller))
        case .flowEnd: await actor.send(.flowEnd)
        case .flowEndSettled:
            actor.flags.fail("land failed")
            await actor.send(.flowEnd)
        case .coreEnd: await actor.send(.coreEnd)
        }
        if !hazard.ends {
            // The engine's step is over: the host's waiter is still registered, and the host
            // releases it itself.
            let registered = await actor.registered
            #expect(registered == [.host(hostWaiterTicket)], "host waiter gone after \(hazard)")
            await actor.send(.hostRelease(key: hostKey))
            // Before any bounded read: a step after the release's and the wake's segment, by
            // which both callers were answered.
            await actor.send(.noop)
            try #require(await actor.holds(caller) == false, "the flow's caller was dropped unanswered after \(hazard)")
            try #require(await actor.hostUnanswered == false, "the host's caller was dropped unanswered after \(hazard)")
        }
        if hazard.ends {
            // Before any bounded read: a step after the end's segment, by which both callers
            // were answered. An empty barrier table would also describe a dropped answer.
            await actor.send(.noop)
            try #require(await actor.holds(caller) == false, "the flow's caller was dropped unanswered after \(hazard)")
            try #require(await actor.hostUnanswered == false, "the host's caller was dropped unanswered after \(hazard)")
        }
        // The flow's side: the hazard's own answer.
        let flowAnswer = await raceHangBound(flow).map(outcome)
        let expected: String
        switch hazard {
        case .flowRelease: expected = "success 7"
        case .wake: expected = "cancelled"
        case .flowEnd: expected = "\(TurnError.closed)"
        case .flowEndSettled: expected = "\(FlowError.landFailed("land failed", at: FlowPlace(link: 0, phase: .wait)))"
        // The core's plain end: the driver ends the flow's wait `.ended`, through the hook.
        case .coreEnd: expected = "\(TurnError.closed)"
        }
        #expect(flowAnswer == expected, "the flow's answer after \(hazard)")
        await actor.send(.noop)

        let log = await actor.log
        let unanswered = await actor.hostUnanswered
        #expect(log == [hazard.ends ? "host 1001 ended" : "host 1001 released"], "the host payload's outcomes after \(hazard)")
        #expect(unanswered == false, "the host caller still holds its continuation after \(hazard)")
        // The engine took the flow's own wait itself where it takes (the walks, on the commit
        // and on the settlement); a wait it left would end through the hook after its record
        // is gone, as a stray. The core's plain end ends it through the hook as the instance's own.
        #expect(await actor.strayFlowWaits == 0, "the flow's own wait reached the hook as a stray after \(hazard)")
        host.cancel() // cleanup: an unanswered host caller answers "cancelled" here instead of hanging
        let answer = await raceHangBound(host).map(outcome)
        #expect(answer == (hazard.ends ? "closed" : "success 1001"))
    }

    /// The lost-wait check's journal holds the removals of the waits the engine filed, and
    /// nothing of the host's own: with a flow parked and no engine step, a host's waits coming
    /// and going leave it empty (it would otherwise grow until the next engine step).
    @Test("A host's own waits released while a flow is parked leave nothing in the lost-wait journal",
          .enabled(if: lostWaitCheckIsBuilt, "the lost-wait journal is a debug build's"))
    func hostsRemovalsAreNotJournaled() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("barrier wait #1"))
        for n in 2...4 {
            let host = Task { try await actor.sendAndWait(.park(key: "k"), cancellation: .cancelsCall) }
            try #require(await actor.fixture.reach("barrier wait #\(n)"))
            await actor.send(.hostRelease(key: "k"))
            try #require(await actor.hostUnanswered == false)
            #expect(await raceHangBound(host).map(outcome) == "success 1001")
        }
        #expect(await actor.journaledRemovals == 0)
        #expect(await actor.registered.count == 1)
        await actor.send(.flowRelease)
        #expect(await raceHangBound(flow).map(outcome) == "success 7")
        #expect(await actor.lostWaits == 0)
    }

    @Test("The host's release of a shared key leaves the flow's waiter: the flow stays parked until its own release")
    func hostReleaseLeavesTheFlowsWaiter() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park(key: "k"), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }
        let instance = try #require(await actor.flowInstance)

        await actor.send(.hostRelease(key: "k"))
        #expect(await raceHangBound(host).map(outcome) == "success 1001")
        // Stop here if the release took it: `flowRelease` would then find nobody, and the read
        // below would wait out its bound.
        try #require(await actor.registered.map(\.flow) == [instance], "the host's release took the flow's waiter")
        #expect(await actor.log == ["host 1001 released"])
        #expect(await actor.lostWaits == 0)

        await actor.send(.flowRelease)
        #expect(await raceHangBound(flow).map(outcome) == "success 7")
        #expect(await actor.registered == [])
    }

    @Test("A flow's wait that times out next to a host waiter on the same key: the hook takes it as the flow's, and the host's waiter keeps its registration")
    func flowsWaitTimesOut() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.beginTimed, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park(key: "k"), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }

        actor.clock.release(through: 5)
        // The hook's step first: a hook that dropped the wait would leave the instance on
        // record, and the read of its answer would wait out the bound.
        guard await actor.fixture.reach("wait ended #1") else { return }
        try #require(await actor.flowsOnRecord == 0, "the hook didn't take the flow's wait")
        #expect(await raceHangBound(flow).map(outcome) == "\(FlowError.deadline(link: 0))")
        #expect(await actor.registered == [.host(hostWaiterTicket)])
        #expect(await actor.log == [], "the host's hook handled the flow's wait")

        await actor.send(.hostRelease(key: "k"))
        #expect(await raceHangBound(host).map(outcome) == "success 1001")
    }

    @Test("A host waiter that times out next to a parked flow on the same key: the hook leaves it to the host, and the flow stays parked")
    func hostsWaitTimesOut() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park(key: "k", timeoutSeconds: 5), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }
        let instance = try #require(await actor.flowInstance)

        actor.clock.release(through: 5)
        guard await actor.fixture.reach("wait ended #1") else { return }
        try #require(await actor.log == ["host 1001 timedOut"], "the hook didn't leave the host's wait to the host")
        try #require(await actor.registered.map(\.flow) == [instance], "the host's timeout took the flow's waiter")
        #expect(await raceHangBound(host).map(outcome) == "timedOut")
        #expect(await actor.lostWaits == 0)

        await actor.send(.flowRelease)
        #expect(await raceHangBound(flow).map(outcome) == "success 7")
    }

    /// The hook matches a `.flow` wait to its instance by the registration its record names (the
    /// caller and the serial), not by the instance in the payload alone: a stray `.flow(i)`
    /// wait (another caller, another key) that ends while `i` is still parked isn't `i`'s wait.
    /// It is answered as a stray, and `i` stays parked.
    @Test("A stray .flow wait that ends while its instance is parked ends alone: the stray's caller is answered, and the flow is released normally afterwards",
          arguments: [true, false])
    func strayEndsWhileTheInstanceIsParked(timesOut: Bool) async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let instance = try #require(await actor.flowInstance)
        let stray = Task { try await actor.sendAndWait(.fileFlowWait(key: "z", timeoutSeconds: timesOut ? 5 : nil), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }

        // The stray's wait ends: by its budget, or by its caller's cancel (a withdraw).
        if timesOut { actor.clock.release(through: 5) } else { stray.cancel() }
        guard await actor.fixture.reach("wait ended #1") else { return }
        await actor.send(.noop)
        // The flow is still parked on its own wait, with its record.
        try #require(await actor.flowsOnRecord == 1, "the stray's end ended the flow")
        try #require(await actor.registered.map(\.flow) == [instance], "the flow's own waiter")
        #expect(await raceHangBound(stray).map(outcome) == (timesOut ? "timedOut" : "cancelled"))
        #expect(await actor.strayFlowWaits == 1)
        #expect(await actor.lostWaits == 0)
        #expect(await actor.log == [], "the host was handed a .flow wait")

        await actor.send(.flowRelease)
        #expect(await raceHangBound(flow).map(outcome) == "success 7")
        #expect(await actor.strayFlowWaits == 1, "the flow's own wait was counted as a stray")
        #expect(await actor.registered == [])
    }

    /// A second holder of an instance's payload on the instance's own key (a host can't build
    /// the payload, but it is handed them; this file builds one through `@testable`). The
    /// takes match the caller too, so the flow's release, the wake and both ends leave it
    /// registered, and the hook's guard ends it: counted, and answered once.
    @Test("A second caller holding an instance's payload on the instance's own key is left by every take and ended by the hook",
          arguments: HostWaiterHazard.allCases)
    func sameKeyTwin(_ hazard: HostWaiterHazard) async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let instance = try #require(await actor.flowInstance)
        let caller = try #require(await actor.flowCaller)
        let twin = Task { try await actor.sendAndWait(.fileFlowWait(key: "k"), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }

        switch hazard {
        case .flowRelease: await actor.send(.flowRelease)
        case .wake:
            actor.flags.cancel(caller)
            await actor.send(.wake(caller))
        case .flowEnd: await actor.send(.flowEnd)
        case .flowEndSettled:
            actor.flags.fail("land failed")
            await actor.send(.flowEnd)
        case .coreEnd: await actor.send(.coreEnd)
        }
        if !hazard.ends {
            // The take left the twin registered: it is still there, holding the payload.
            try #require(await actor.registered.map(\.flow) == [instance], "the take took the second holder as the instance's wait")
            _ = await raceHangBound(flow)
            await actor.send(.flowEnd)
        }
        await actor.send(.noop)
        // The end's hook reached the twin, and its caller no longer holds a continuation.
        try #require(await actor.hostUnanswered == false, "the second holder's caller was dropped unanswered")
        #expect(await raceHangBound(twin).map(outcome) == "\(TurnError.closed)")
        #expect(await actor.strayFlowWaits == 1)
        #expect(await actor.log == [], "the host was handed a flow's wait")
        #expect(await actor.registered == [])
    }

    /// A `.flow` waiter is the engine's wherever it is: one filed for another caller on a
    /// second key, for an instance parked on "k", isn't that instance's wait (the record names
    /// its own registration), so the end's walk leaves it, the driver ends it `.ended`, and
    /// `flowWaitEnded` takes it (true) and answers its caller. This stray differs from the
    /// instance's wait in caller and key both; the case that isolates the registration (the
    /// same caller, the same payload) is `FlowPartThreeTests.aWaitFiledAgainIsNotTheInstancesOwn`.
    @Test("A .flow waiter on another key than its instance's is left by the end's walk and answered once by the hook")
    func strayFlowWaiter() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let stray = Task { try await actor.sendAndWait(.fileFlowWait(key: "z"), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }

        // The host's own release of that key takes `.host` waiters only: the stray one stays.
        await actor.send(.hostRelease(key: "z"))
        await actor.send(.flowEnd)
        #expect(await raceHangBound(flow).map(outcome) == "\(TurnError.closed)")
        await actor.send(.noop)
        try #require(await actor.hostUnanswered == false, "the stray .flow waiter's caller still holds its continuation")
        #expect(await raceHangBound(stray).map(outcome) == "\(TurnError.closed)")
        #expect(await actor.strayFlowWaits == 1)
        #expect(await actor.log == [], "the host was handed a .flow wait")
        #expect(await actor.registered == [])
    }

    /// The check runs in part 1, so it also runs in a step whose final check then fails. The exit
    /// it staged is dropped with the rest of that step, and the instance, whose wait the check
    /// consumed, is marked to wait for the land's end: counted once, and not found again by the
    /// steps that follow. (A check that left the instance as it was would count it at every step.)
    @Test("A lost wait found in a step whose final check fails is counted once: later steps don't find it again, and the land's end answers both callers",
          .enabled(if: lostWaitCheckIsBuilt, "the lost-wait check is a debug build's"))
    func lostWaitInAStepThatSettles() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park(key: "k"), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }
        await actor.send(.hostReleaseByKeyAlone(key: "k"))
        #expect(await raceHangBound(host).map(outcome) == "success 1001")

        actor.flags.fail("land failed")
        let second = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        // The second begin's step settles, and answers its own caller with the land's failure.
        #expect(await raceHangBound(second).map(outcome) == "\(FlowError.landFailed("land failed", at: FlowPlace(link: 0, phase: .wait)))")
        #expect(await actor.lostWaits == 1, "the lost wait is found in the step that settles, in part 1")
        // Another step that settles: the instance is marked, so it isn't found a second time.
        let third = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        #expect(await raceHangBound(third).map(outcome) == "\(FlowError.landFailed("land failed", at: nil))")
        #expect(await actor.lostWaits == 1, "the same lost wait was counted again")
        #expect(await actor.flowsOnRecord == 1, "the first flow waits for the land's end")
        // The exit log is the commit's: the `waitLost` exit the settled step dropped left no
        // line, and each begin that ended in its settlement left its own.
        let settled = await actor.exitLog
        #expect(!settled.contains { $0.contains("waitLost") }, "a dropped exit left a line: \(settled)")
        #expect(settled == ["f2 framework(landFailed)", "f3 framework(landFailed)"])

        await actor.send(.flowEnd)
        #expect(await raceHangBound(flow).map(outcome) == "\(FlowError.landFailed("land failed", at: FlowPlace(link: 0, phase: .running)))")
        #expect(await actor.lostWaits == 1)
        #expect(await actor.flowsOnRecord == 0)
        // The end answers the first flow, with one line.
        #expect(await actor.exitLog == ["f2 framework(landFailed)", "f3 framework(landFailed)", "f1 framework(landFailed)"])
    }

    /// The host breaks the rule: it releases the flow's key with `Turn.release(where:)`, which
    /// takes the flow's waiter and drops it. A released wait steps no hook, so only the engine's
    /// check can see it (a debug build's, at its next step). A release build has no check: the
    /// case is skipped there by name, since without the check the first caller is answered only
    /// at the land's end.
    @Test("A host's release(where:) that took a flow's waiter is found at the next engine step: the instance ends with waitLost, its caller answered",
          .enabled(if: lostWaitCheckIsBuilt, "the lost-wait check is a debug build's"))
    func lostWaitIsFound() async throws {
        let actor = HostWaiterActor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park(key: "k"), cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }

        await actor.send(.hostReleaseByKeyAlone(key: "k"))
        #expect(await raceHangBound(host).map(outcome) == "success 1001")
        #expect(await actor.registered == [], "the flow's waiter is still registered")
        #expect(await actor.lostWaits == 0)

        // The next engine step: another flow begins.
        let next = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #3") else { return }
        // The check ran in the step that filed the second flow's wait: read its count before
        // the first flow's answer, which nobody sends without it.
        guard await actor.lostWaits == 1 else {
            Issue.record("the lost wait wasn't found")
            await actor.send(.flowEnd)
            return
        }
        #expect(await raceHangBound(flow).map(outcome) == "\(FlowError.waitLost(link: 0))")
        await actor.send(.flowEnd)
        _ = await raceHangBound(next)
    }
}
