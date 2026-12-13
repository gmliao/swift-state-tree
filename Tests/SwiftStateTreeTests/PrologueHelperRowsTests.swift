// One row per step helper's prologue (#1425 S4, the second track's findings on #1430): each row
// goes red when its helper's prologue is removed, which the rows of the other files don't pin.
// Also the drains whose own steps' prologue fails the land, and the init and leave drives that
// run on a land a failure posted between their steps failed.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport

private func rowFailure(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

/// Set once by the row, read by a land's handler.
private final class RowFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

@Suite("Each step helper takes the mail in its prologue (#1425 S4)", .serialized, .timeLimit(.minutes(1)))
struct PrologueHelperRowsTests {
    /// `withFlowFrameUnlessFailed`: a flow begun after a failure was posted never enters the engine.
    @Test("a flow begun after a posted failure runs no link")
    func flowBeginSkipsTheEngineOnAFailedPrologue() async throws {
        let ran = RowFlag()
        let definition = Land("row-flow-begin", using: PrologueState.self) { Rules {} }
        let trigger = FlowDefinition<KeeperModel>(
            name: "records-its-link",
            links: [.apply("ran") { _, _, value in ran.set(); return value }],
            hasCaller: false,
            onDrain: { _, _ in .failed(CancellationError()) },
            onSuperseded: { _, _ in .failed(CancellationError()) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) }
        )
        let keeper = LandKeeper(flowTesting: definition, initialState: PrologueState(), flowDefinitions: [trigger]) // keeper-entry: allow the row begins a test flow through the keeper's test port (#1425)
        await keeper.awaitInitialization()
        keeper.notePendingFailure(rowFailure("before the flow"))
        await keeper.testPort.flow(.begin(definition: 0, value: 0))
        #expect(keeper.failure?.detail == "before the flow")
        #expect(!ran.isSet, "the flow's link ran on a land its step's prologue failed")
    }

    /// Class (b)'s premise: a drain's begin runs on a land whose drain cause is set, so a failure
    /// posted there stays in the mailbox (`failLand` keeps the first cause) and no prologue of
    /// the teardown fails the land (the begin asserts it).
    @Test("a failure posted at a stop's drain begin doesn't fail the land")
    func drainBeginPrologueCannotFailTheLand() async throws {
        let definition = Land("row-drain-begin", using: PrologueState.self) { Rules {} }
        let port = PrologueCountingTransport()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row posts from the keeper's in-turn probe (#1425)
        await keeper.awaitInitialization()
        let posted = RowFlag()
        await keeper.setInTurnProbeForTesting { [weak keeper] label in
            if label == "drain-flow-begin" { posted.set(); keeper?.notePendingFailure(rowFailure("at the drain's begin")) }
        }
        try #require(await withinHangBound { await keeper.forceShutdown() }, "the stop never returned")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(posted.isSet, "the drain's begin was reached")
        #expect(keeper.failure == nil)
        #expect(keeper.destructionCause == .forceShutdown, "\(String(describing: keeper.destructionCause))")
        #expect(port.failureNotices == 0, "\(port.failureNotices)")
    }

    /// Finding 9: the empty room's drain claim whose prologue fails the land joins the
    /// failure's teardown (the claim's step sets the drain's cause, so before it a failure
    /// applies). The real timer fires, held at `.destroyTimerFired`; the failure is posted at the
    /// claim, inside the firing's entry, so the entry's prologue saw none (Codex r2 F6 on #1430).
    @Test("the empty room's drain claim whose prologue failed the land becomes the failure's teardown")
    func drainClaimJoinsTheFailureTeardown() async throws {
        let definition = Land("row-drain-claim", using: PrologueState.self) {
            Rules {}
            Lifetime { DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in } }
        }
        let port = PrologueCountingTransport()
        let labels = EventLog()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row posts from the keeper's in-turn probe (#1425)
        await keeper.awaitInitialization()
        let postedAtClaim = RowFlag()
        await keeper.setInTurnProbeForTesting { [weak keeper] label in
            labels.append(label)
            if label == "drain-claim", keeper?.failure == nil {
                postedAtClaim.set()
                keeper?.notePendingFailure(rowFailure("at the drain's claim"))
            }
        }
        let fired = WatermarkGate()
        defer { fired.release() }
        await keeper.installHolds { point in
            guard point == .destroyTimerFired else { return }
            await fired.enterAndWait()
        }
        let (p, c, s) = (PlayerID("p1"), ClientID("c1"), SessionID("s1"))
        try await keeper.join(playerID: p, clientID: c, sessionID: s) // keeper-entry: allow the row's player, whose leave empties the room (#1425)
        try await keeper.leave(playerID: p, clientID: c, sessionID: s) // keeper-entry: allow the leave that arms the empty-room timer (#1425)
        guard await fired.waitUntilEntered("the empty-room timer fires") else { return }
        #expect(keeper.failure == nil, "control: no failure before the timer's entry")
        fired.release()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(labels.events.contains("drain-claim"), "the claim was reached: \(labels.events)")
        #expect(postedAtClaim.isSet, "the failure was posted at the claim, inside the firing's entry")
        #expect(keeper.failure?.detail == "at the drain's claim", "\(labels.events) \(String(describing: keeper.destructionCause))")
        #expect(keeper.destructionCause == .failed, "\(String(describing: keeper.destructionCause))")
        #expect(port.failureNotices == 1, "\(port.failureNotices)")
    }

    /// The drive initialization (`OnFailure`): a failure OnInitialize posts fails the land, the
    /// drive's later steps run on it, and the port is told once, with no other call.
    @Test("the drive initialization on a failure OnInitialize posted: one notice, no port call")
    func initDriveOnAFailurePostedBetweenItsSteps() async throws {
        let failure = rowFailure("init drive mail")
        let port = PrologueCountingTransport()
        let box = PrologueKeeperBox()
        let definition = Land("row-init-drive", using: PrologueState.self) {
            Rules {}
            Lifetime { OnInitialize { state, _ in state.value = 1; box.note(failure) } }
        }
        let keeper = KeeperInitializationPath.$forNewKeepers.withValue(.drive) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper( // keeper-entry: allow the row defers the initialization to post from its handler (#1425)
                    definition: definition, initialState: PrologueState(), autoStartLoops: false,
                    landID: "row-init-drive:\(UUID().uuidString)", transport: port
                )
            }
        }
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        try? await core.ensureInitialized()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(keeper.failure?.detail == failure.detail)
        #expect(port.callsSinceMark.isEmpty, "\(port.callsSinceMark)")
        #expect(port.failureNotices == 1, "\(port.failureNotices)")
    }

    /// The leave, on both paths (`OnFailure`): a failure OnLeave posts fails the land; the
    /// leave's caller is answered, and the port is told once.
    @Test("a leave whose OnLeave posted a failure is answered, and the port is told once", arguments: [KeeperLeavePath.drive, .flow])
    func leaveOnAFailurePostedBetweenItsSteps(path: KeeperLeavePath) async throws {
        let failure = rowFailure("leave mail")
        let port = PrologueCountingTransport()
        let box = PrologueKeeperBox()
        let definition = Land("row-leave", using: PrologueState.self) {
            Rules {
                OnLeave { state, _ in
                    box.note(failure)
                    state.value += 1
                }
            }
        }
        let keeper = KeeperLeavePath.$forNewKeepers.withValue(path) {
            LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row posts from the land's own OnLeave (#1425)
        }
        await keeper.awaitInitialization()
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        let (p, c, s) = (PlayerID("p1"), ClientID("c1"), SessionID("s1"))
        try await keeper.join(playerID: p, clientID: c, sessionID: s) // keeper-entry: allow the row's player, for its leave (#1425)
        let leave = Task<Bool, any Error> { try await keeper.leave(playerID: p, clientID: c, sessionID: s); return true } // keeper-entry: allow the leave whose OnLeave posts (#1425)
        let answered = await resultWithinHangBound(leave)
        #expect(answered != nil, "the leave's caller was never answered")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(keeper.failure?.detail == failure.detail)
        #expect(port.failureNotices == 1, "\(port.failureNotices)")
    }
}

