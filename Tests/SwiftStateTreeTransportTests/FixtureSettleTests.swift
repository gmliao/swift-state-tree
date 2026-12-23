// The fixture settle's own rows (#1626 part b, `Notes/plans/2026-12-16-settle-helper.md` PR 1):
// the keys the adapter's settle check treats as live at rest match the source, a fixture at rest
// settles, and a held executor is named while another fixture beside it still settles (the
// settle is scoped to its fixture).

import Foundation
import Testing
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct SettleFixtureState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    init() {}
}

private func makeSettleFixtureLand() -> LandDefinition<SettleFixtureState> {
    Land("settle-fixture", using: SettleFixtureState.self) {
        Rules { OnJoin { state, _ in state.joins += 1 } }
    }
}

/// A transport whose session frames wait at a gate: the outbound writer stays busy until the
/// test opens it.
private actor GatedFramesTransport: Transport {
    var delegate: TransportDelegate?
    let gate: TestGate
    private(set) var framesSent = 0

    init(gate: TestGate) { self.gate = gate }
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) { framesSent += 1 }
    func sendSessionFrames(_ frames: [SessionFrame]) async {
        await gate.arrive()
        framesSent += frames.count
    }
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {}
    func closeSession(_ sessionID: SessionID) async {}
}

/// A WebSocket connection whose sends wait at a gate: the session's drain stays busy.
private struct GatedConnection: WebSocketConnection {
    let gate: TestGate
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { await gate.arrive() }
    func close() async throws {}
}

/// A transport whose closes wait at a gate: a detached close stays in flight.
private actor GatedCloseTransport: Transport {
    var delegate: TransportDelegate?
    let gate: TestGate
    init(gate: TestGate) { self.gate = gate }
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async { await gate.arrive() }
    func closeSession(_ sessionID: SessionID) async { await gate.arrive() }
}

@Suite("The fixture settle: the adapter's keys at rest, a fixture at rest, a held executor named (#1626 b)", .timeLimit(.minutes(2)))
struct FixtureSettleTests {
    /// Keys a step starts and no step ends stay live while the adapter is at rest, so the
    /// adapter's settle check must ignore them, or every settle hangs. The list is derived from
    /// the source, as the plan's P2 grep: a new never-ended key fails here until it's added.
    @Test("the adapter's keys live at rest are the keys the source starts and never ends, plus its timer's")
    func keysLiveAtRestMatchTheSource() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("Sources/SwiftStateTreeTransport")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }.sorted()
        var started: Set<String> = [], ended: Set<String> = []
        let start = try Regex(#"turn\.start\(\.([A-Za-z]+)"#), end = try Regex(#"turn\.end\(\.([A-Za-z]+)"#)
        for file in files {
            let source = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            for match in source.matches(of: start) { if let name = match.output[1].substring { started.insert(String(name)) } }
            for match in source.matches(of: end) { if let name = match.output[1].substring { ended.insert(String(name)) } }
        }
        #expect(!started.isEmpty, "the grep found no started keys: the pattern no longer matches the source")
        // `.lagTimer` and `.flipTimer` end, but each is live while its timer runs, like a
        // keeper's loop (#1625 C3: a join's flip timeout waits on the core's clock).
        let timers: Set<String> = ["lagTimer", "flipTimer"]
        #expect(AdapterMachine.liveAtRestKeyNames == started.subtracting(ended).union(timers),
                "keys started and never ended: \(started.subtracting(ended).sorted()); the check ignores \(AdapterMachine.liveAtRestKeyNames.sorted())")
        // The names and the predicate agree. A new key can't be left out of the predicate (its
        // switch is exhaustive, so the build fails); these lines pin which side each key is on.
        #expect(AdapterMachine.isLiveAtRest(.joinAnswers) && AdapterMachine.isLiveAtRest(.land) && AdapterMachine.isLiveAtRest(.lagTimer))
        #expect(AdapterMachine.isLiveAtRest(.entryRetires) && AdapterMachine.isLiveAtRest(.actionCompletions), "the keys #1623 and #1632 start and never end")
        #expect(!AdapterMachine.isLiveAtRest(.freeze) && !AdapterMachine.isLiveAtRest(.freezeResume(1)) && !AdapterMachine.isLiveAtRest(.inboundDrain(1)))
        #expect(AdapterMachine.isLiveAtRest(.flipTimer(1)), "a flip timeout waits on the clock, as the lag timer does")
        #expect(!AdapterMachine.isLiveAtRest(.action(1)), "an action in flight (#1632) is work a settle waits for")
    }

    #if DEBUG
    @Test("G a staged output and its callback recheck the gate at delivery", arguments: [false, true])
    func stagedGate(_ close: Bool) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        let domain = land.keeper.domain, gate = TestGate()
        defer { gate.open() }
        await land.adapter.waitForOutboundIdleForTesting()
        let before = await land.transport.sends
        let dropped = await land.adapter.framesDroppedLandFailed
        await domain.holdNextDequeueForTesting { await gate.arrive() }
        await domain.enqueueForSettle {}
        try #require(await gate.waitForArrivals(1))
        await land.adapter.runInCoreSegmentForTesting { adapter in
            adapter.enqueueOutbound(Data([1]), to: UntypedPayloadLand.session)
            adapter.afterDelivery { $0.enqueueOutbound(Data([2]), to: UntypedPayloadLand.session) }
        }
        #expect(await domain.deferredWork.count == 2)
        if close { land.adapter.closeOutputs(for: notedFailure) }
        gate.open()
        await domain.waitForDelivery()
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == before + (close ? 0 : 2))
        #expect(await land.adapter.framesDroppedLandFailed == dropped + (close ? 2 : 0))
        await land.keeper.forceShutdown()
    }

    @Test("M2 a batch arriving after the wait and draining after markers forces a quiet pass")
    func drainAcrossSample() async throws {
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(),
                                                   transport: UntypedPayloadTransport())
        let domain = harness.keeper.domain
        let gate = TestGate(), log = EventLog()
        defer { gate.open() }
        var settle = FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter))
        settle.afterDeliveryWait = {
            await domain.holdNextDequeueForTesting { await gate.arrive() }
            await domain.enqueueHeldBatch { log.append("delivery") }
            #expect(await gate.waitForArrivals(1))
        }
        settle.afterMarkers = {
            #expect(log.events.isEmpty)
            // This batch appends no successor. Only completion can advance it.
            let queued = await domain.deferredWork
            #expect(queued.count == 1)
            gate.open()
            await domain.waitForDelivery()
            #expect(await domain.deferredWork.generation == queued.generation &+ 1)
        }
        let result = await settle.settle()
        #expect(result == .settled(passes: 2))
        #expect(log.events == ["delivery"])
    }

    @Test("A dequeued domain batch stays in flight until delivery and downstream work")
    func domainDeliveryInFlight() async throws {
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(),
                                                   transport: UntypedPayloadTransport())
        let cores = FixtureCores(keeper: harness.keeper, adapter: harness.adapter)
        let domain = harness.keeper.domain
        let gate = TestGate()
        defer { gate.open() }
        let log = EventLog()
        await domain.holdNextDequeueForTesting { await gate.arrive() }
        await domain.enqueueForSettle { log.append("downstream") }
        try #require(await gate.waitForArrivals(1))
        #expect(await cores.inFlight.deferredBatches == 1)
        let stalled = await FixtureSettle(cores).settle(within: .milliseconds(300))
        #expect(stalled == .hung(notIdle: ["deferred batches"]))
        #expect(log.events.isEmpty)
        gate.open()
        let quiet = await FixtureSettle(cores).settle()
        #expect(quiet.isSettled)
        #expect(log.events == ["downstream"])
        #expect(await cores.inFlight.isIdle)
    }
    #endif

    @Test("a fixture at rest after a join settles")
    func aFixtureAtRestSettles() async throws {
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: UntypedPayloadTransport())
        _ = try await harness.join("p1", session: "s1")
        let outcome = await FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter)).settle()
        #expect(outcome.isSettled, "\(outcome)")
        #expect(await FixtureCores(keeper: harness.keeper, adapter: harness.adapter).inFlight.isIdle)
    }

    /// A join's answer stopped at `.keeperJoinOutcome`, after its keeper outcome came back and
    /// before its post: work outside both cores. A hook that holds it without parking keeps the
    /// settle busy, so an installed hook alone never counts as at rest (Review S2 on #1640); the
    /// same hold parked through the port is at rest.
    @Test("a held answer is at rest only when its hold is parked", arguments: [false, true])
    func aHeldAnswerIsAtRestOnlyWhenParked(parked: Bool) async throws {
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: UntypedPayloadTransport())
        let gate = TestGate()
        defer { gate.open() }
        let port = AdapterTestPort(adapter: harness.adapter)
        await harness.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) {
            if parked { await port.parked(on: gate) } else { await gate.arrive() }
        }.hook)
        let call = harness.begin(join: "p1", session: "s1")
        #expect(await gate.waitForArrivals(1), "the answer never reached its hold")
        let settle = FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter))
        if parked {
            let outcome = await settle.settle()
            #expect(outcome.isSettled, "a parked hold isn't at rest: \(outcome)")
        } else {
            // The bound only ends a wait for an event the gate keeps from coming; it orders nothing.
            let held = await settle.settle(within: .milliseconds(300))
            // By mail the reply waits in the adapter's mailbox, so the core reads busy first; the
            // label is the calls path's (Review's ruling on the 1c-3 sort, row 26).
            if harness.adapter.membershipChannel == .calls {
                #expect(held == .hung(notIdle: ["join answer's work"]))
            } else {
                #expect(!held.isSettled, "a held answer is at rest: \(held)")
            }
        }
        gate.open()
        _ = try await harness.reply(of: call)
        let after = await settle.settle()
        #expect(after.isSettled, "\(after)")
    }

    /// Review-2 on #1654: a parked hold that is opened is no longer at rest, from `open()` on.
    /// The hold's body stops once more after its gate opens (`released`, not parked), which is
    /// where the old unpark's hop left a window: the answer's work must read busy there, not at
    /// rest before the work the gate let go runs.
    @Test("an opened parked hold is busy until its body returns (Review-2 on #1654)")
    func anOpenedParkedHoldIsBusy() async throws {
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: UntypedPayloadTransport())
        let gate = TestGate(), released = TestGate()
        defer { gate.open(); released.open() }
        let port = AdapterTestPort(adapter: harness.adapter)
        await harness.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) {
            await port.parked(while: { !gate.isOpened }) {
                await gate.arrive()
                await released.arrive()
            }
        }.hook)
        let call = harness.begin(join: "p1", session: "s1")
        #expect(await gate.waitForArrivals(1), "the answer never reached its hold")
        let settle = FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter))
        let held = await settle.settle()
        #expect(held.isSettled, "a parked hold isn't at rest: \(held)")
        gate.open()
        #expect(await released.waitForArrivals(1), "the body never passed its gate")
        // Read directly, no bound to expire: the opened hold's work is busy, though its body
        // hasn't returned and its unpark hasn't run.
        let cores = FixtureCores(keeper: harness.keeper, adapter: harness.adapter)
        #expect(await cores.inFlight.joinAnswerWork > 0, "an opened hold still counted as parked")
        released.open()
        _ = try await harness.reply(of: call)
        let after = await settle.settle()
        #expect(after.isSettled, "\(after)")
    }

    /// #1640 F2: a WebSocket send still blocked in its session's drain keeps the settle busy;
    /// the final read re-reads the drains, so a send queued after a flush's markers isn't missed.
    @Test("a send blocked in a session's drain is named (#1640 F2)")
    func aBlockedSendIsNamed() async throws {
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: transport)
        let gate = TestGate()
        defer { gate.open() }
        let session = SessionID("blocked")
        _ = await transport.handleConnection(sessionID: session, connection: GatedConnection(gate: gate))
        // Counting is a harness's opt-in; the settle turns it on at its pass, after this send.
        await transport.countPendingSendsForHarness()
        await transport.send(Data("frame".utf8), to: .session(session))
        #expect(await gate.waitForArrivals(1), "the drain never reached its send")
        let fixture = FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter, webSocket: transport))
        // The bound only ends a wait for an event the gate keeps from coming; it orders nothing.
        #expect(await fixture.settle(within: .milliseconds(300)) == .hung(notIdle: ["send drains"]))
        #expect(await FixtureCores(keeper: harness.keeper, adapter: harness.adapter, webSocket: transport).inFlight.pendingSends == 1)
        gate.open()
        let after = await fixture.settle()
        #expect(after.isSettled, "\(after)")
    }

    /// #1640 F2, the second track's S4b: a send queued after the pass's flush markers (from the
    /// markers' hook) isn't covered by the flush, so only the final read's pending-send count
    /// sees it. The settle must not return `.settled` while that send is still with the drain.
    @Test("a send queued behind the flush markers keeps the settle busy until written (#1640 F2)")
    func aSendBehindTheFlushMarkersIsNamed() async throws {
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: transport)
        let gate = TestGate()
        defer { gate.open() }
        let session = SessionID("behind-marker")
        _ = await transport.handleConnection(sessionID: session, connection: GatedConnection(gate: gate))
        // Open: it only counts the hook's first run, so the send goes in once.
        let queued = TestGate()
        queued.open()
        // The first pass's markers are queued: the send goes in behind them, owed when the
        // flush returns.
        await transport.setFlushMarkersQueuedForTesting {
            guard queued.arrivalCount == 0 else { return }
            await queued.arrive()
            await transport.send(Data("behind".utf8), to: .session(session))
        }
        let fixture = FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter, webSocket: transport))
        // The bound only ends a wait for an event the gate keeps from coming; it orders nothing.
        #expect(await fixture.settle(within: .milliseconds(300)) == .hung(notIdle: ["send drains"]))
        #expect(queued.arrivalCount == 1, "control: the send went in behind the markers")
        gate.open()
        let after = await fixture.settle()
        #expect(after.isSettled, "\(after)")
        #expect(await transport.pendingSendCount == 0, "the send was written")
    }

    /// #1640 F3: a detached close (`closeSessionDetached`) still in the transport keeps the
    /// settle busy, tracked for tests or not.
    @Test("a detached close still in the transport is named (#1640 F3)")
    func aDetachedCloseIsNamed() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let harness = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: GatedCloseTransport(gate: gate))
        await harness.adapter.closeSessionDetached(SessionID("s1"), generation: nil)
        #expect(await gate.waitForArrivals(1), "the detached close never reached the transport")
        let fixture = FixtureSettle(FixtureCores(keeper: harness.keeper, adapter: harness.adapter))
        // The bound only ends a wait for an event the gate keeps from coming; it orders nothing.
        #expect(await fixture.settle(within: .milliseconds(300)) == .hung(notIdle: ["detached closes"]))
        gate.open()
        let after = await fixture.settle()
        #expect(after.isSettled, "\(after)")
    }

    /// Fixture A's writer waits at a gate: its settle names the writer. Fixture B, built beside
    /// it in the same test, settles: nothing of A's is read by B's settle.
    @Test("a held writer is named, and another fixture beside it still settles")
    func aHeldWriterIsNamedAndTheSettleIsScoped() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let busy = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: GatedFramesTransport(gate: gate))
        let quiet = try await AdapterTestHarness(makeSettleFixtureLand(), initialState: SettleFixtureState(), transport: UntypedPayloadTransport())
        _ = try await busy.join("p1", session: "s1")
        _ = try await quiet.join("p1", session: "s1")
        #expect(await gate.waitForArrivals(1), "the busy fixture's writer never reached its transport")

        let busySettle = FixtureSettle(FixtureCores(keeper: busy.keeper, adapter: busy.adapter))
        let quietSettle = FixtureSettle(FixtureCores(keeper: quiet.keeper, adapter: quiet.adapter))
        #expect(await quietSettle.settle().isSettled, "the quiet fixture's settle read the busy one")
        // The bound only ends a wait for an event the gate keeps from coming; it orders nothing.
        #expect(await busySettle.settle(within: .milliseconds(300)) == .hung(notIdle: ["outbound writer"]))

        gate.open()
        let after = await busySettle.settle()
        #expect(after.isSettled, "\(after)")
    }
}

#if DEBUG
extension TurnDomain {
    func enqueueHeldBatch(_ action: @escaping @Sendable () -> Void) {
        delivery.append(action)
        delivery.drain(on: self)
    }

    /// Queues as many empty batches as one drain runs, and returns how many. The last holds the
    /// dequeue after it, which is the first of the next drain.
    func enqueueFullDrainForTesting(thenHold hold: @escaping @Sendable () async -> Void) -> Int {
        for _ in 1..<delivery.limit { delivery.append {} }
        delivery.append { self.delivery.hold = hold }
        return delivery.limit
    }

    func enqueueForSettle(_ action: @escaping @Sendable () -> Void) {
        delivery.append { self.delivery.append(action) }
        delivery.drain(on: self)
    }
}
#endif

#if !DEBUG
extension TransportAdapter {
    /// Breaks the core's rule that a dead key has no open request: drops `key` and leaves its
    /// requests open. False: the key wasn't live.
    func dropKeyKeepingItsRequestsForTesting(_ key: AdapterMachine.Key) -> Bool {
        core.rt.live.removeValue(forKey: key) != nil
    }
}
#endif
