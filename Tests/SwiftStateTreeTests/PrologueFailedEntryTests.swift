// The entries whose prologue can fail the land: every exit reaches the step's end, and a flow
// settled outside a batch doesn't end a committed frame's inputs (#1425, the second track's
// findings on #1430). Rows red first, from the second track's probes.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport

@Suite("An entry whose prologue failed the land ends its step (#1425)", .timeLimit(.minutes(2)))
struct PrologueFailedEntryTests {
    /// Finding 4 (M2): the abandonment's early return still reaches `endOfStep`.
    @Test("an abandonment whose prologue failed the land requests the teardown")
    func abandonedEntryStartsFailureTeardown() async throws {
        let definition = Land("review-abandon", using: PrologueState.self) { Rules {} }
        let port = PrologueCountingTransport()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let read = await abandonWithMail(core, keeper)
        #expect(read.applied, "The abandonment's prologue applied the failure")
        #expect(read.teardownRequested, "The entry that applied the failure should request its teardown")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(port.failureNotices == 1, "one teardown, one notice: \(port.failureNotices)")
    }

    /// Finding 4's twin (M2): the wait end's flow return (a stray flow wait, which the engine
    /// counts and answers) reaches `endOfStep` too, once, though both the entry's and no other
    /// prologue ran on that exit.
    @Test("a flow wait end whose prologue failed the land requests the teardown, once")
    func flowWaitEndStartsFailureTeardownOnce() async throws {
        let definition = Land("review-wait-end", using: PrologueState.self) { Rules {} }
        let port = PrologueCountingTransport()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let read = await endFlowWaitWithMail(core, keeper)
        #expect(read.applied, "the wait end's prologue applied the failure")
        #expect(read.teardownRequested, "the entry that applied the failure requests its teardown")
        #expect(read.strays == 1, "the engine's stray branch ran: \(read.strays)")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(keeper.destructionCause == .failed, "\(String(describing: keeper.destructionCause))")
        #expect(port.failureNotices == 1, "one teardown, one notice: \(port.failureNotices)")
    }

    /// Finding 8 (S3, on main before this PR): a flow settled outside a batch fails the land between frames.
    @Test("a flow settled after a committed tick doesn't end that tick's inputs")
    func flowSettlementDoesNotMarkAnAlreadyCommittedTickAsUnapplied() async throws {
        let failure = LandFailure(kind: .syncPlan, detail: "after tick commit", position: LandFailurePosition(stage: .syncPhase))
        let box = PrologueKeeperBox()
        let definition = Land("review-flow-record", using: PrologueState.self) {
            Rules {}
            Lifetime { Tick(every: .seconds(3600)) { state, _ in state.value += 1 } }
        }
        let trigger = FlowDefinition<KeeperModel>(
            name: "post-before-final-check",
            links: [.apply("post") { _, _, value in box.note(failure); return FlowApplied(value) }],
            hasCaller: false,
            onDrain: { _, _ in .failed(CancellationError()) },
            onSuperseded: { _, _ in .failed(CancellationError()) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) }
        )
        let keeper = LandKeeper(flowTesting: definition, initialState: PrologueState(), flowDefinitions: [trigger]) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        await keeper.stepTickOnce() // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        #expect(await keeper.currentState().value == 1)
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        await keeper.testPort.flow(.begin(definition: 0, value: 0))
        let actual = try #require(keeper.failure)
        #expect(actual.position.tickId == 0)
        #expect(actual.position.endsInputs != true, "The flow settled outside the already committed tick")
    }

    /// A control (green before the fix): F6a-1's prologue before the entry agrees with its final check.
    @Test("the initialization flow fails on mail before its entry, and at its final check", arguments: [false, true])
    func initializationBeforeEntryAndAtFinalCheck(midEntry: Bool) async throws {
        let failure = LandFailure(kind: .syncPlan, detail: "init mail", position: LandFailurePosition(stage: .syncPhase))
        let port = PrologueCountingTransport()
        let box = PrologueKeeperBox()
        let definition = Land("review-init", using: PrologueState.self) {
            Rules {}
            Lifetime {
                OnInitialize { state, _ in
                    state.value = 1
                    if midEntry { box.note(failure) }
                }
            }
        }
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper( // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
                definition: definition, initialState: PrologueState(), enableLiveStateHashRecording: true,
                autoStartLoops: false, landID: "review-init:\(UUID().uuidString)", transport: port
            )
        }
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        if !midEntry { keeper.notePendingFailure(failure) }
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let accepted: Bool
        do {
            try await core.ensureInitialized()
            accepted = true
        } catch {
            accepted = false
        }
        #expect(accepted == midEntry)
        #expect(keeper.failure?.detail == failure.detail)
        #expect(await keeper.currentState().value == (midEntry ? 1 : 0))
        #expect(port.callsSinceMark.isEmpty)
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let frames = await recorder.getAllFrames()
        #expect(frames.contains(where: { $0.initialize != nil }) == midEntry)
        #expect(frames.flatMap(\.syncMarkers).allSatisfy { $0.kind != .initialize })
        // The closed port is told once (#698), as the drive initialization's row asserted before
        // F6c-1 deleted that path (Review on #1430's remerge).
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(port.failureNotices == 1, "\(port.failureNotices)")
    }
}

private func endFlowWaitWithMail(_ owner: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>) -> (applied: Bool, teardownRequested: Bool, strays: Int) {
    keeper.notePendingFailure(LandFailure(kind: .syncPlan, detail: "wait-end mail", position: LandFailurePosition(stage: .syncPhase)))
    // A flow wait no instance holds: the engine answers nothing for `.answered` and returns.
    let entry = BarrierEntry<KeeperModel>(key: .tick(nil), payload: .flow(FlowInstanceID(raw: 9000)), timer: nil, serial: BarrierSerial(raw: 9000))
    owner.core.stepWaitEnded(InputID(raw: 9000), entry, .answered)
    return (keeper.failure != nil, owner.core.read { $0.drainRequested }, owner.core.read { $0.flows.strayFlowWaits })
}

private func abandonWithMail(_ owner: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>) -> (applied: Bool, teardownRequested: Bool) {
    keeper.notePendingFailure(LandFailure(kind: .syncPlan, detail: "abandonment mail", position: LandFailurePosition(stage: .syncPhase)))
    owner.core.stepAbandoned(RequestID(raw: 9000), .noResult)
    return (keeper.failure != nil, owner.core.read { $0.drainRequested })
}
