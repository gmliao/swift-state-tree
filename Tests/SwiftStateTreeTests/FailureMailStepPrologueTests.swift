// Tests/SwiftStateTreeTests/FailureMailStepPrologueTests.swift
//
// #1425: a step can act on the land while a posted land failure sits in the core's mailbox,
// untaken. Each row pins one member of that class: the step must not reach the transport, or
// lose the failure, once the failure was posted.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct PrologueState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

/// An in-turn transport that counts what reaches it: sync phases, server events, and failure
/// notices. `mark()` starts a fresh count of the calls that aren't failure notices.
final class PrologueCountingTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    private var failures = 0
    private var marked = 0

    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async { record("event") }
    func onLandDestroyed() async {}
    func landDidFail(_ failure: LandFailure) async { lock.withLock { failures += 1 } }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        record("syncPhase(includeSync: \(includeSync), events: \(events.count))")
        return InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}

    private func record(_ call: String) { lock.withLock { calls.append(call) } }
    /// Starts the count of calls `callsSinceMark` reads.
    func mark() { lock.withLock { marked = calls.count } }
    var callsSinceMark: [String] { lock.withLock { Array(calls[marked...]) } }
    var failureNotices: Int { lock.withLock { failures } }
}

/// The keeper a land's own handler posts to: set once the keeper exists, read by the handler.
final class PrologueKeeperBox: @unchecked Sendable {
    private let lock = NSLock()
    private var post: (@Sendable (LandFailure) -> Void)?
    func set(_ post: @escaping @Sendable (LandFailure) -> Void) { lock.withLock { self.post = post } }
    func note(_ failure: LandFailure) { lock.withLock { post }?(failure) }
}

private let prologueFailure = LandFailure(kind: .syncPlan, detail: "posted in the step", position: LandFailurePosition(stage: .syncPhase))

@Suite("A posted failure is taken before a step acts on the land (#1425)", .timeLimit(.minutes(1)), .resolverDeadlinesOff, .serialized)
struct FailureMailStepPrologueTests {
    /// MF3 (initialize): OnInitialize's handler is held inside `.initialize`'s step, a failure is
    /// posted from the test's thread, then the handler returns. The step's transport phase must
    /// not run on a land that failed: no transport call after the post, and one failure notice.
    @Test("MF3: a failure posted while OnInitialize's handler runs: no transport call after the post, one failure notice")
    func failurePostedDuringOnInitialize() async throws {
        let hold = FailureMailStepHold()
        defer { hold.open() }
        let definition = Land("prologue-initialize", using: PrologueState.self) {
            Rules {}
            Lifetime {
                OnInitialize { state, _ in
                    hold.block()
                    state.value = 1
                }
            }
        }
        let transport = PrologueCountingTransport()
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, landID: "prologue-initialize:\(UUID().uuidString)", transport: transport) // keeper-entry: allow OnInitialize's step must be held inside its synchronous handler, which the harness has no seam for
        }
        let entries = hold.entered.events.count
        let initializing = Task { await keeper.awaitInitialization() } // keeper-entry: allow the first forwarded entry starts the held initialization
        guard await hold.entered.waitFor({ $0.count > entries }) else {
            Issue.record("OnInitialize's handler never ran"); return
        }
        transport.mark()
        keeper.notePendingFailure(prologueFailure)
        hold.open()
        _ = await raceDeadline(testHangBound) { await initializing.value }
        #expect(!hold.entered.events.contains("timed out"), "the handler's hold ran out before the release")
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the posted failure never failed the land")
        #expect(transport.callsSinceMark.isEmpty, "the step reached the transport after the post: \(transport.callsSinceMark)")
        // The notice goes out from the failure's teardown, after the step: read it once the drain ends.
        if case .timedOut = await raceDeadline(testHangBound, { await keeper.waitUntilDrained() }) {
            Issue.record("the failure's drain never ended"); return
        }
        #expect(transport.failureNotices == 1, "failure notices: \(transport.failureNotices)")
    }

    /// MF3 (syncDue): the StateSync handler is held inside `.syncDue`'s step, a failure is posted,
    /// then the handler returns. The sync phase after it must not run on a land that failed.
    @Test("MF3: a failure posted while the StateSync handler runs: no sync phase after the post, one failure notice")
    func failurePostedDuringTheSyncHandler() async throws {
        let hold = FailureMailStepHold()
        defer { hold.open() }
        let armed = PrologueArm()
        let definition = Land("prologue-sync", using: PrologueState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in state.value += 1 }
                StateSync(every: .seconds(3600)) { _, _ in
                    if armed.isArmed { hold.block() }
                }
            }
        }
        let transport = PrologueCountingTransport()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, landID: "prologue-sync:\(UUID().uuidString)", transport: transport) // keeper-entry: allow the sync step must be held inside its synchronous StateSync handler, which the harness has no seam for
        await keeper.awaitInitialization() // keeper-entry: allow the sync row's setup
        await keeper.stepTickOnce() // keeper-entry: allow a tick dirties the state, so the sync phase has work
        let core = try #require(keeper.liveTurns)
        armed.arm()
        let entries = hold.entered.events.count
        let syncing = Task { await core.driveSyncDueForTesting(now: nil, tickDeadline: nil) }
        guard await hold.entered.waitFor({ $0.count > entries }) else {
            Issue.record("the StateSync handler never ran"); return
        }
        transport.mark()
        keeper.notePendingFailure(prologueFailure)
        hold.open()
        _ = await raceDeadline(testHangBound) { await syncing.value }
        #expect(!hold.entered.events.contains("timed out"), "the handler's hold ran out before the release")
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the posted failure never failed the land")
        #expect(transport.callsSinceMark.isEmpty, "the sync step reached the transport after the post: \(transport.callsSinceMark)")
        // The notice goes out from the failure's teardown, after the step: read it once the drain ends.
        if case .timedOut = await raceDeadline(testHangBound, { await keeper.waitUntilDrained() }) {
            Issue.record("the failure's drain never ended"); return
        }
        #expect(transport.failureNotices == 1, "failure notices: \(transport.failureNotices)")
    }

    /// Review's row (the class's fourth member): OnInitialize's own handler posts the failure, on
    /// the step's thread. The initialization's next step must take it: once `awaitInitialization`
    /// returns, the land has failed.
    @Test("A failure OnInitialize's handler posts is applied by the time awaitInitialization returns")
    func failurePostedByOnInitializeItself() async throws {
        let box = PrologueKeeperBox()
        let definition = Land("prologue-initialize-self", using: PrologueState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                OnInitialize { state, _ in
                    state.value = 1
                    box.note(prologueFailure)
                }
            }
        }
        let transport = PrologueCountingTransport()
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, landID: "prologue-initialize-self:\(UUID().uuidString)", transport: transport) // keeper-entry: allow the handler posts to its own keeper, which must exist before the initialization starts
        }
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        await keeper.awaitInitialization() // keeper-entry: allow the first forwarded entry starts the initialization
        #expect(keeper.failure?.detail == prologueFailure.detail, "the failure OnInitialize posted is unapplied after awaitInitialization: \(String(describing: keeper.failure))")
        #expect(keeper.destructionCause == .failed, "cause \(String(describing: keeper.destructionCause))")
    }

    /// Review's answers row: a failure noted while the keeper is idle (the mail stepped, nothing
    /// applied it yet), then a join and an action arrive. Each step's prologue fails the land
    /// first, so neither is admitted: both get an error, no handler runs, and the state keeps its
    /// value.
    /// On a tick land the action's intake is a query (`.admitAction`), so this also covers the
    /// query entry's prologue (#1425 (a)).
    @Test("A join and an action arriving with a failure already noted both answer an error: no handler runs, no write", arguments: [false, true])
    func joinAndActionAfterANotedFailure(tick: Bool) async throws {
        let ran = EventLog()
        let definition = answersDefinition(ran, tick: tick)
        let transport = PrologueCountingTransport()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, landID: "prologue-answers:\(UUID().uuidString)", transport: transport) // keeper-entry: allow the failure must be noted, not applied, before the entries, which the harness has no seam for
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) } // keeper-entry: allow the action's sender, joined before the failure
        let mailbox = try #require(keeper.liveTurns?.mailbox)
        keeper.notePendingFailure(prologueFailure)
        let stepped = await raceDeadline(testHangBound) { while !mailbox.isEmpty { await Task.yield() } } // wall-clock: the mailbox has no drain event to wait on; a condition poll, bounded
        guard case .finished = stepped else { Issue.record("the mail never stepped"); return }
        let before = ran.events
        let joined: (any Error)? = await { do { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")); return nil } catch { return error } }() // keeper-entry: allow the join under test
        #expect(joined != nil, "the join was admitted on a land with a noted failure")
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: FailureMailBlockingAction.self),
            payload: AnyCodable(FailureMailBlockingAction(value: 7))
        )
        let acted: (any Error)? = await { do { _ = try await keeper.handleActionEnvelope(envelope, playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")); return nil } catch { return error } }() // keeper-entry: allow the action under test
        #expect(acted != nil, "the action succeeded on a land with a noted failure")
        #expect(ran.events == before, "a handler ran after the failure was noted: \(ran.events)")
        #expect(await keeper.currentState().value == 0, "the action wrote the state")
        #expect(keeper.failure?.detail == prologueFailure.detail, "\(String(describing: keeper.failure))")
    }
}

/// The answers row's land: OnJoin and the action log what ran; a tick land has a tick.
private func answersDefinition(_ ran: EventLog, tick: Bool) -> LandDefinition<PrologueState> {
    if tick {
        return Land("prologue-answers-tick", using: PrologueState.self) {
            Rules {
                OnJoin { _, ctx in ran.append("join:\(ctx.playerID.rawValue)") }
                HandleAction(FailureMailBlockingAction.self) { state, action, _ in
                    ran.append("action")
                    state.value = action.value
                    return FailureMailAck(ok: true)
                }
            }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
    }
    return Land("prologue-answers", using: PrologueState.self) {
        Rules {
            OnJoin { _, ctx in ran.append("join:\(ctx.playerID.rawValue)") }
            HandleAction(FailureMailBlockingAction.self) { state, action, _ in
                ran.append("action")
                state.value = action.value
                return FailureMailAck(ok: true)
            }
        }
    }
}

/// Arms a handler's hold after the setup's own calls of it.
final class PrologueArm: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    var isArmed: Bool { lock.withLock { armed } }
}
