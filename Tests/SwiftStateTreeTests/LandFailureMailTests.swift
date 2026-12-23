// Tests/SwiftStateTreeTests/LandFailureMailTests.swift
//
// #1335 F5-0: a land failure found outside a turn reaches the keeper as the core's
// `landFailure` mail, which steps the core whatever the land's tick (#999).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct FailureMailState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@PlainData
struct FailureMailOutput: ResolverOutput {
    let value: Int
}

/// Never returns, and ignores cancellation, until its row's gate opens. Each row names its own
/// gate (`key`), so one row's open or arrivals never reach another's (#1425 S4).
@PlainData
struct FailureMailStuckResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = FailureMailOutput
    let key: String
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]
    static func gate(_ key: String) -> TestGate {
        lock.withLock {
            if let gate = gates[key] { return gate }
            let gate = TestGate()
            gates[key] = gate
            return gate
        }
    }
    func resolve(_ deps: NoServices) async throws -> FailureMailOutput {
        await Self.gate(key).arrive()
        return FailureMailOutput(value: 0)
    }
}

@Payload
struct FailureMailAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct FailureMailBlockingAction: ActionPayload {
    typealias Response = FailureMailAck
    let value: Int
}

/// Holds the action's synchronous handler inside the keeper's step: it says it entered, then
/// blocks its thread until `whileHeld`'s thread releases it. One per row: a release left over
/// from an earlier row would let the next row's handler through.
///
/// The post and the release come from a Foundation Thread the row starts, never from pool work:
/// the handler blocks a cooperative-pool thread, and with one pool thread
/// (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`) an async test body could not run until it returned
/// (#1721). Both waits are bounded, and a bound that is hit fails the row (`timedOut`).
final class FailureMailStepHold: @unchecked Sendable {
    let entered = EventLog()
    private let reached = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    func block() {
        entered.append("entered")
        reached.signal()
        // blocking-wait: own thread (released by `whileHeld`'s Foundation Thread)
        if release.wait(timeout: .now() + .seconds(60)) == .timedOut { entered.append("timed out") }
    }
    func open() { release.signal() }
    /// Starts a Foundation Thread that waits until the handler is held, runs `body` there (while
    /// the step runs), then releases the handler.
    func whileHeld(_ body: @escaping @Sendable () -> Void) {
        Thread { [self] in
            // blocking-wait: own thread (this Thread)
            guard reached.wait(timeout: .now() + .seconds(60)) == .success else {
                entered.append("never held")
                return
            }
            body()
            release.signal()
        }.start()
    }
    /// Whether a bound was hit: the handler's or the thread's.
    var timedOut: Bool { entered.events.contains { $0 == "timed out" || $0 == "never held" } }
}

private let mailFailure = LandFailure(kind: .syncPlan, detail: "f5-0", position: LandFailurePosition(stage: .syncPhase))

@Suite("A land failure as the core's mail (#1335 F5-0)", .timeLimit(.minutes(2)), .resolverDeadlinesOff, .serialized)
struct LandFailureMailTests {
    /// #999: on a tick land, a failure the transport reports while OnInitialize's resolvers run
    /// was queued for a tick that can't start before the initialization ends. As mail it steps
    /// the core at once: the land fails, and the join waiting for the initialization ends.
    @Test("#999: a tick land that fails during OnInitialize's resolvers ends the initialization's waiters, with the init deadline off")
    func tickLandFailureDuringInitializationEndsTheWaiters() async throws {
        let key = "during-initialization:\(UUID().uuidString)"
        let gate = FailureMailStuckResolver.gate(key)
        defer { gate.open() }
        let definition = Land("failure-mail-999", using: FailureMailState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                OnInitialize().prepare { _, _ in FailureMailStuckResolver(key: key) } apply: { _, _, _ in }
            }
        }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on: the timeout would end the wait")
        let keeper = LandKeeper(definition: definition, initialState: FailureMailState()) // keeper-entry: allow the tick land whose OnInitialize resolver hangs is the case under test (#999); the harness settles initialization first
        #expect(await gate.waitForArrivals(1), "OnInitialize's resolver never ran")
        let ended = EventLog()
        let join = Task { () -> String in
            defer { ended.append("join") }
            do {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the join waits on the held initialization (#999)
                return "joined"
            } catch {
                return "\(type(of: error))"
            }
        }
        #expect(await keeper.waitForInitializationWaitersForTesting(1), "the join never waited for the initialization")

        keeper.notePendingFailure(mailFailure)
        await keeper.submitLandFailure(mailFailure)
        #expect(await keeper.waitForFailureForTesting(hangBound: .seconds(5)), "the failure didn't end the land during the initialization")
        guard await ended.waitFor("join") else {
            Issue.record("the join waiting for the initialization was never answered"); return
        }
        let outcome = await join.value
        #expect(outcome != "joined", "a join on a land that failed during its initialization: \(outcome)")
    }

    /// A failure posted mid-step, then a re-entry refused at a port call of the same step: the
    /// join's OnJoin is held inside the batch, the failure is posted, and the batch's join report
    /// re-enters. The join flow's drain re-reads take the mail before the report, so the posted
    /// failure is the land's first cause, not the sentinel's `keeperReentry` (plan §3.1 (b)).
    @Test("A failure posted while a join's batch runs, then its join report refused: the posted failure is the land's cause")
    func failurePostedBeforeAnInStepRefusalIsTheCause() async throws {
        let hold = FailureMailStepHold()
        defer { hold.open() }
        let definition = Land("failure-mail-then-reentry", using: CoreDiffState.self) {
            Rules {
                OnJoin { state, ctx in
                    hold.block()
                    state.log.append("join:\(ctx.playerID.rawValue)")
                }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: CoreDiffState()) // keeper-entry: allow the join's batch must be held inside its synchronous OnJoin, which the harness has no seam for
        let trace = CoreDiffTrace()
        let port = CoreDiffTraceTransport(trace)
        await keeper.setTransport(port)
        port.armReportReentry(keeper)
        hold.whileHeld { keeper.notePendingFailure(mailFailure) }
        let join = Task {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the join whose batch is held
        }
        _ = await join.result
        #expect(!hold.timedOut, "a hold's bound ran out: \(hold.entered.events)")
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the land never failed")
        #expect(trace.all.contains("re-enter submitSyncStream from the report"), "the join report didn't re-enter: \(trace.all)")
        #expect(keeper.failure?.detail == mailFailure.detail, "the sentinel's cause won over the posted failure: \(String(describing: keeper.failure))")
    }

    /// A failure submitted before any forwarded entry: the core steps the mail before the keeper
    /// binds its side store (the bind is lazy: the init's eager start task or the first forwarded
    /// entry, whichever runs first), so the failure's
    /// input must wait for `.startLand`, as the submit's input did before F5-0. Stepped at once,
    /// it borrowed the unbound side and trapped the process (a worker's serial runs on #1371).
    @Test("A failure submitted before the keeper's first forwarded entry waits for the land's start, then fails the land")
    func failureSubmittedBeforeTheFirstEntryWaitsForTheStart() async throws {
        let definition = Land("failure-mail-before-start", using: FailureMailState.self) { Rules {} }
        // No eager start either: the init's own `startOwned` task would race the mail's wake,
        // which is the window this pins (it bound first in most runs).
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper(definition: definition, initialState: FailureMailState(), autoStartLoops: false) // keeper-entry: allow the case needs a keeper with no forwarded entry and no eager start, which every harness entry is
        }
        let mailbox = try #require(keeper.liveTurns?.mailbox)
        await keeper.submitLandFailure(mailFailure)
        // The mail's own step runs first: nothing has bound the side store yet.
        let stepped = await raceDeadline(testHangBound) { while !mailbox.isEmpty { await Task.yield() } } // wall-clock: the mailbox has no drain event to wait on; a condition poll, bounded
        guard case .finished = stepped else { Issue.record("the mail never stepped"); return }
        #expect(keeper.failure == nil, "the failure applied before the land started")
        // The first forwarded entry binds and starts the land; the waiting failure then applies.
        _ = await keeper.currentState() // keeper-entry: allow the first forwarded entry is the case's point
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the failure submitted before the start never applied")
        #expect(keeper.failure?.detail == mailFailure.detail, "\(String(describing: keeper.failure))")
    }

    /// #999 for a failure submitted before the start (Codex on #1371): the stashed failure is
    /// queued at `.startLand`, which steps before `.initialize`, so no resolver run is in flight
    /// yet. A tick land's pending item would wait for a tick that can't start while OnInitialize's
    /// resolver hangs; the failure applies at once instead, and `.initialize` ends by the drain.
    @Test("#999: a failure submitted before a tick land's start fails it at the start, before OnInitialize runs, with the deadline off")
    func failureSubmittedBeforeATickLandsStartFailsIt() async throws {
        let key = "before-start:\(UUID().uuidString)"
        let gate = FailureMailStuckResolver.gate(key)
        defer { gate.open() }
        let definition = Land("failure-mail-before-start-999", using: FailureMailState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                OnInitialize().prepare { _, _ in FailureMailStuckResolver(key: key) } apply: { _, _, _ in }
            }
        }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on: the timeout would end the wait")
        let failure = LandFailure(kind: .eventEncode, detail: "event lost before the bind", position: LandFailurePosition(stage: .eventFlush))
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper(definition: definition, initialState: FailureMailState(), autoStartLoops: false) // keeper-entry: allow the case needs a keeper with no forwarded entry and no eager start, which every harness entry is
        }
        let mailbox = try #require(keeper.liveTurns?.mailbox)
        await keeper.submitLandFailure(failure)
        let stepped = await raceDeadline(testHangBound) { while !mailbox.isEmpty { await Task.yield() } } // wall-clock: the mailbox has no drain event to wait on; a condition poll, bounded
        guard case .finished = stepped else { Issue.record("the mail never stepped"); return }
        // The first forwarded entry binds and starts the land; its initialization's resolver hangs.
        let start = Task { _ = await keeper.currentState() } // keeper-entry: allow the first forwarded entry is the case's point
        defer { start.cancel() }
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the failure waited for a tick behind the hung initialization")
        // What the row pins (#1425 S4): the stashed failure is queued at `.startLand`, ahead of
        // `.initialize`, so the land fails before OnInitialize's resolvers start and the
        // initialization ends by the drain. The hanging resolver is never reached: it is the
        // control that a resolver run, had one started, couldn't end the wait.
        _ = await raceDeadline(testHangBound) { await keeper.awaitInitialization() } // keeper-entry: allow the initialization's end after the failure
        #expect(gate.arrivalCount == 0, "OnInitialize's resolver ran on a land that had already failed")
        #expect(keeper.failure?.kind == .eventEncode, "\(String(describing: keeper.failure))")
    }

    /// A failure posted while a step runs (the adapter closes its gate on its own thread) is
    /// taken by the step's own read at the end of its apply (`finishApply`): the land fails in
    /// that step, with the failure ending the step's inputs, not in the mail step after it.
    @Test("A failure posted from another thread while an action's step runs fails the land in that step: its position ends the step's inputs")
    func failurePostedMidStepFailsThatStep() async throws {
        let hold = FailureMailStepHold()
        defer { hold.open() }
        let definition = Land("failure-mail-mid-step", using: FailureMailState.self) {
            Rules {
                HandleAction(FailureMailBlockingAction.self) { state, action, _ in
                    hold.block()
                    state.value = action.value
                    return FailureMailAck(ok: true)
                }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: FailureMailState()) // keeper-entry: allow the step must be held inside its synchronous handler, which the harness has no seam for
        try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the sender of the held action
        // The step is blocked in the handler: the thread's post lands while it runs. A note alone,
        // as `closeAndNoteOutsideTurn`'s synchronous half posts before its submit: without the
        // step's own take the note waits for a later step, and none comes here.
        hold.whileHeld { keeper.notePendingFailure(mailFailure) }
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: FailureMailBlockingAction.self),
            payload: AnyCodable(FailureMailBlockingAction(value: 1))
        )
        let action = Task {
            try await keeper.handleActionEnvelope(envelope, playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the action whose step is held
        }
        _ = await action.result
        #expect(!hold.timedOut, "a hold's bound ran out: \(hold.entered.events)")
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the posted failure never failed the land")
        let failure = keeper.failure
        #expect(failure?.detail == mailFailure.detail, "\(String(describing: failure))")
        #expect(failure?.position.endsInputs == true, "the failure was applied by a later step, not the held one: \(String(describing: failure?.position))")
    }
}
