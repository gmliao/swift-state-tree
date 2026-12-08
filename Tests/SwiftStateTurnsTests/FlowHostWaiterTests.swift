import Foundation
import SwiftStateTurns
import Testing

// D36 (#954 step 3b): a host's own barrier waiter next to a flow's. The engine releases by key
// (or every key, at the end) and keeps only the waits its records own, so a host waiter is taken
// out of the table and never answered. Until the pin on `BarrierPayload` goes, the host's waiter
// holds f1001, an instance no flow owns.

final class HostWaiterFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled: Set<InputID> = []
    private var failure: String?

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

    init() {
        let fixture = Fixture()
        let flags = HostWaiterFlags()
        self.fixture = fixture
        self.flags = flags
        core = TurnCore(machine: HostWaiterMachine(), behavior: flags, queueLimit: 64, maxReleasesPerBatch: 16,
                        clock: TestClock(fixture: fixture))
        core.onDiagnostic = { fixture.observe($0) }
    }

    @concurrent nonisolated func perform(_: Int) async -> HostWaiterMachine.Input? { nil }
    func flush(_: consuming [Int]) {}

    var registered: [FlowInstanceID] { core.barrierPayloadsForTesting }
    var log: [String] { core.read { $0.log } }
    var flowCaller: InputID? { core.read { $0.flows.records.first?.value.caller } }
    var hostUnanswered: Bool { core.read { $0.host }.map(core.hasWaiterForTesting) ?? false }
}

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
    @Test("a host waiter survives the engine's take and gets its own outcome once",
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
            #expect(registered == [hostWaiterInstance], "host waiter gone after \(hazard)")
            await actor.send(.hostRelease(key: hostKey))
        }
        _ = await raceHangBound(flow)
        await actor.send(.noop)

        let log = await actor.log
        let unanswered = await actor.hostUnanswered
        #expect(log == [hazard.ends ? "host f1001 ended" : "host f1001 released"], "the host payload's outcomes after \(hazard)")
        #expect(unanswered == false, "the host caller still holds its continuation after \(hazard)")
        host.cancel() // cleanup: an unanswered host caller answers "cancelled" here instead of hanging
        let answer = await raceHangBound(host).map(outcome)
        #expect(answer == (hazard.ends ? "closed" : "success 1001"))
    }
}
