import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeMessagePack
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import Logging
import SwiftStateTurns

@StateNodeBuilder
struct SyncLagTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0
    /// Dynamic keys, so MessagePack's broadcast key scope has slots to reset.
    @Sync(.broadcast)
    var tags: [String: Int] = [:]
    /// A value JSON can't encode (NaN) makes a full view fail to encode whole.
    @Sync(.broadcast)
    var speeds: [String: Double] = [:]
    /// Converts until its token is tripped (`SyncLagFragile`).
    @Sync(.broadcast)
    var fragile: SyncLagFragile = SyncLagFragile()
}

/// A value whose conversion throws once its token is in `trippedTokens`. Tripping it writes no
/// state, so a test can make a field throw at the plan it chooses.
@PlainData
struct SyncLagFragile: Codable, Sendable, Equatable, SnapshotValueConvertible {
    struct Fault: Error {}
    var token: Int = 0
    nonisolated(unsafe) private static var trippedTokens: Set<Int> = []
    private static let lock = NSLock()
    static func trip(_ token: Int) { lock.withLock { _ = trippedTokens.insert(token) } }
    func toSnapshotValue() throws -> SnapshotValue {
        if Self.lock.withLock({ Self.trippedTokens.contains(token) }) { throw Fault() }
        return .int(token)
    }
}

/// Path hashes for the MessagePack fixture: dynamic key slots need them.
private let syncLagPathHashes: [String: UInt32] = Dictionary(
    uniqueKeysWithValues: ["count", "tags", "tags.*", "speeds", "speeds.*"].map { ($0, DeterministicHash.fnv1a32($0)) }
)

@Payload
struct SyncLagIncrementEvent: ClientEventPayload {
    public init() {}
}

@Payload
struct SyncLagIncrementAction: ActionPayload {
    typealias Response = SyncLagIncrementResponse
    public init() {}
}

@Payload
struct SyncLagIncrementResponse: ResponsePayload {
    let ok: Bool
}

/// Sets `speeds["p"]` to NaN, or removes it.
@Payload
struct SyncLagSpeedAction: ActionPayload {
    typealias Response = SyncLagIncrementResponse
    let nan: Bool
    public init(nan: Bool) { self.nan = nan }
}

/// The lag tests' clock: the adapter core's, moved by hand (`HeldTurnClock`). The lag timer and
/// the lag decisions read it (#546 B2-D6).
typealias SyncLagManualClock = HeldTurnClock

/// The land of the sync-lag adapter tests: a counter, tags and speeds, changed by actions.
func syncLagTestLand() -> LandDefinition<SyncLagTestState> {
    Land("sync-lag-test", using: SyncLagTestState.self) {
        AccessControl { UnverifiedTakeover() }  // takes over by name, without a token (#1097 step 6)
        ClientEvents { Register(SyncLagIncrementEvent.self) }
        ServerEvents { Register(Opcode107MessageEvent.self) }
        Rules {
            HandleEvent(SyncLagIncrementEvent.self) { state, _, _ in
                state.count += 1
            }
            HandleAction(SyncLagIncrementAction.self) { state, _, _ in
                state.count += 1
                state.tags["k\(state.count)"] = state.count
                return SyncLagIncrementResponse(ok: true)
            }
            HandleAction(SyncLagSpeedAction.self) { state, action, _ in
                state.speeds["p"] = action.nan ? .nan : nil
                return SyncLagIncrementResponse(ok: true)
            }
        }
    }
}

/// The adapter side of sync-lag tracking (#332): frames carry an increasing sequence, acks reach
/// the lag state without the keeper, and a lagging reader is resynced in place.
@Suite("Sync lag: the adapter", .joinBudgetOff)
struct TransportAdapterSyncLagTests {
    struct Fixture {
        let adapter: TransportAdapter
        let keeper: LandKeeper<SyncLagTestState>
        let transport: Opcode107RecordingTransport
        let clock: SyncLagManualClock
        let binary: Bool
        let sessionID = SessionID("sess-lag")
        let clientID = ClientID("cli-lag")
        let playerID = PlayerID("player-lag")

        /// The state-update frames recorded since the last call, in order, as `(opcode, seq)`;
        /// `merged` for one inside an opcode 107 frame.
        func stateFrames() async throws -> [(op: Int, seq: UInt64, merged: Bool)] {
            let messages = await transport.recordedMessages()
            await transport.clearMessages()
            if binary {
                // `[op, seq, …]`, or merged into opcode 107: `[107, [op, seq, …], …]`.
                func uint(_ value: MessagePackValue) -> UInt64? {
                    switch value {
                    case .uint(let n): return n
                    case .int(let n) where n >= 0: return UInt64(n)
                    default: return nil
                    }
                }
                return messages.compactMap { data in
                    guard case .array(var array)? = try? unpack(data), let first = array.first else { return nil }
                    var merged = false
                    if uint(first) == 107, array.count > 1, case .array(let inner) = array[1] {
                        array = inner
                        merged = true
                    }
                    guard array.count > 1, let op = uint(array[0]), (1...3).contains(op),
                          let seq = uint(array[1]) else { return nil }
                    return (Int(op), seq, merged)
                }
            }
            return try messages.compactMap { data in
                guard let array = try JSONSerialization.jsonObject(with: data) as? [Any],
                      let op = array.first as? Int, (1...3).contains(op) else { return nil }
                let seq = try #require(array.count > 1 ? SyncAckFrame.syncSequence(array[1]) : nil)
                return (op, seq, false)
            }
        }

        /// Changes the state (an action the keeper has applied when this returns), then syncs.
        /// `session`/`client`: the sender, when it isn't the fixture's own session.
        func bump(session: SessionID? = nil, client: ClientID? = nil) async throws {
            try await change(session: session, client: client)
            await adapter.syncNow()
            await adapter.waitForOutboundIdleForTesting()
        }

        /// Changes the state without a sync of its own (an in-turn sync may still run in the
        /// action's turn).
        func change(session: SessionID? = nil, client: ClientID? = nil) async throws {
            let envelope = ActionEnvelope(
                typeIdentifier: String(describing: SyncLagIncrementAction.self),
                payload: AnyCodable(SyncLagIncrementAction())
            )
            _ = try await keeper.handleActionEnvelope(
                envelope, playerID: playerID, clientID: client ?? clientID, sessionID: session ?? sessionID
            )
        }

        /// Sets `speeds["p"]` to NaN (JSON can't encode it) or removes it, then syncs.
        func setSpeed(nan: Bool) async throws {
            let envelope = ActionEnvelope(
                typeIdentifier: String(describing: SyncLagSpeedAction.self),
                payload: AnyCodable(SyncLagSpeedAction(nan: nan))
            )
            _ = try await keeper.handleActionEnvelope(envelope, playerID: playerID, clientID: clientID, sessionID: sessionID)
            await adapter.syncNow()
            await adapter.waitForOutboundIdleForTesting()
        }

        func ack(_ seq: UInt64, from session: SessionID? = nil) async {
            await adapter.onMessage(SyncAckFrame.encode(seq: seq, binary: binary), from: session ?? sessionID)
        }
    }

    /// `timerInterval`: the lag timer's period. Plan-driven tests keep it out of the way, so
    /// only their own syncs plan.
    func makeFixture(
        timerInterval: Duration = .seconds(3600), binary: Bool = false, syncSequence: Bool = true,
        syncTables: Bool? = nil,
        failViewEncode: Bool = false,
        keeperTransport: Bool = false,
        fragileToken: Int = 0,
        holds: HoldRegistry<TransportAdapterHoldPoint>? = nil,
        policy: SyncLagPolicy? = nil,
        captureJoinCommits: Bool = false,
        notInTurnJoin: Bool = false,
        logger: Logger? = nil
    ) async throws -> Fixture {
        // nil: the environment's side (`USE_SYNC_TABLES`), so the suite runs on either.
        var envConfig = TransportEnvConfig.fromEnvironment()
        if let syncTables { envConfig.useSyncTables = syncTables }
        let definition = syncLagTestLand()
        let transport = Opcode107RecordingTransport()
        let clock = SyncLagManualClock()
        var initial = SyncLagTestState()
        initial.fragile.token = fragileToken
        let keeper = LandKeeper<SyncLagTestState>(definition: definition, initialState: initial)
        let adapter = TransportAdapter(
            keeper: keeper,
            transport: transport,
            landID: "sync-lag-test",
            transportEnvConfig: envConfig,
            encodingConfig: binary
                ? TransportEncodingConfig(
                    message: .messagepack, stateUpdate: .opcodeMessagePack, pathIndex: false, fieldMerge: false, syncSequence: true
                )
                : TransportEncodingConfig(message: .json, stateUpdate: .opcodeJsonArray, syncSequence: syncSequence),
            pathHashes: binary ? syncLagPathHashes : nil,
            logger: logger,
            // As the convenience init does: the test runs its joins, not a router.
            joinsThroughRouter: false,
            clock: clock
        )
        await transport.setDelegate(adapter)
        await adapter.setSyncLagTimerIntervalForTesting(timerInterval)
        if let policy { await adapter.setSyncLagPolicy(policy) }
        if captureJoinCommits { await adapter.captureJoinCommitsForTesting() }
        let fixture = Fixture(adapter: adapter, keeper: keeper, transport: transport, clock: clock, binary: binary)
        if failViewEncode {
            // Every update of the player fails to encode, even its empty fallback.
            let playerID = fixture.playerID
            await adapter.setSyncEncodeFaultForTesting { $0 == playerID }
        }
        // The keeper's failure teardown reaches the adapter's `landDidFail` only through its
        // transport (#535).
        if keeperTransport {
            await keeper.setTransport(adapter)
        }
        // Before the join, so a hold also covers what the join starts.
        if let holds {
            await adapter.installHolds(holds.hook)
        }
        await adapter.onConnect(sessionID: fixture.sessionID, clientID: fixture.clientID)
        if notInTurnJoin {
            // Legacy path, removed with it in PR C (#1333).
            try await simulateRouterJoinNotInTurn(
                adapter: adapter, keeper: keeper,
                sessionID: fixture.sessionID, clientID: fixture.clientID, playerID: fixture.playerID
            )
            return fixture
        }
        do {
            try await simulateRouterJoin(
                adapter: adapter, keeper: keeper,
                sessionID: fixture.sessionID, clientID: fixture.clientID, playerID: fixture.playerID
            )
        } catch where failViewEncode && Self.isLandClosed(error) {
            // The in-turn join's firstSync is the view that doesn't encode: the land ends in the
            // flip's sync phase, and the join answers the land's closing (#1333: the builder-less
            // join returned before its initial sync failed). Since #546 B3-3d 1c-2b the flip runs
            // in the join's own commit step, so the closing can reach the join as the keeper's
            // `LandInputRejection.landClosed` instead of the flip waiter's. The row checks the
            // land's end.
        }
        return fixture
    }

    /// The land's closing, as the flip waiter or the keeper's intake answers it.
    static func isLandClosed(_ error: any Error) -> Bool {
        if case .landClosed? = error as? JoinFlipError { return true }
        if case .landClosed? = error as? LandInputRejection { return true }
        return false
    }

    @Test("The lag timer and the lag decisions run on the adapter core's clock: the wake's pass closes what is due and re-arms one interval later (#546 B2-2)")
    func lagTimerRunsOnTheCoreClock() async throws {
        let interval = Duration.milliseconds(10)
        let f = try await makeFixture(timerInterval: interval)
        let armedAt = f.clock.now
        // The firstSync starts tracking, which arms the timer on the core's clock.
        _ = try #require(try await f.stateFrames().first)
        #expect(await f.clock.waitForSleep(until: armedAt + interval), "the lag timer wasn't armed on the core's clock")
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0)
        // Never acked, past the ack timeout: the wake due on the way runs one pass, which closes.
        f.clock.advance(10.5)
        #expect(await f.clock.waitForSleep(until: f.clock.now + interval), "the timer didn't re-arm after its pass")
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1, "the pass didn't close the unresponsive session")
        await f.adapter.stopSyncLagTimer()
        #expect(await !f.adapter.syncLagTimerRunningForTesting)
    }

    #if DEBUG
    // The hook is DEBUG-only (`onLagPassEndedForTesting`).
    @Test("The lag timer re-arms one interval after its pass ended, not after its wake: a long pass doesn't run the next back to back (Review on #1236)")
    func lagTimerRearmsAfterThePassEnds() async throws {
        let interval = Duration.seconds(1)
        let f = try await makeFixture(timerInterval: interval)
        _ = try #require(try await f.stateFrames().first)
        let clock = f.clock
        // The first pass takes 3 s: the clock moves while it runs.
        let passes = EventLog()
        await f.adapter.onLagPassEndedForTesting {
            guard !passes.events.contains("slow") else { return }
            passes.append("slow")
            clock.advance(3)
        }
        // Past the ack timeout: the wake due on the way runs one pass, which closes. The wake's
        // segment reads 10.5 s; the pass ends 3 s later.
        let woke = clock.now + .milliseconds(10_500)
        clock.advance(10.5)
        let passEnded = woke + .seconds(3)
        #expect(await f.clock.waitForSleep(until: passEnded + interval), "the timer didn't re-arm one interval after the pass ended")
        // Fixed rate from the wake would have armed (in the past) one interval after it, and run
        // a second pass at once.
        #expect(!f.clock.slept(until: woke + interval), "the timer re-armed one interval after its wake")
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
        await f.adapter.onLagPassEndedForTesting(nil)
        await f.adapter.stopSyncLagTimer()
    }

    @Test("A pass with no session tracked lets the timer lapse, and the next tracking starts it again (Review on #1236)")
    func lapsedTimerStartsAgainOnTracking() async throws {
        let interval = Duration.seconds(1)
        let f = try await makeFixture(timerInterval: interval)
        let armedAt = f.clock.now
        _ = try #require(try await f.stateFrames().first)
        #expect(await f.clock.waitForSleep(until: armedAt + interval))
        // The only tracked session leaves: its lag state ends, but the timer still runs.
        await f.adapter.onDisconnect(sessionID: f.sessionID, clientID: f.clientID)
        #expect(await f.adapter.syncLagTimerRunningForTesting)
        let passes = EventLog()
        await f.adapter.onLagPassEndedForTesting { passes.append("pass") }
        // No session tracked: the wake's pass is empty, and the timer lapses.
        f.clock.advance(1)
        #expect(await passes.waitFor("pass"))
        #expect(await !f.adapter.syncLagTimerRunningForTesting, "the timer didn't lapse")
        // A new session's tracking starts it again, one interval from now.
        let rearmAt = f.clock.now + interval
        let second = SessionID("sess-lag-2"), secondClient = ClientID("cli-lag-2")
        await f.adapter.onConnect(sessionID: second, clientID: secondClient)
        try await simulateRouterJoin(
            adapter: f.adapter, keeper: f.keeper, sessionID: second, clientID: secondClient, playerID: PlayerID("player-lag-2")
        )
        #expect(await f.adapter.syncLagTimerRunningForTesting, "the next tracking didn't start the timer")
        #expect(await f.clock.waitForSleep(until: rearmAt), "the restarted timer wasn't armed")
        await f.adapter.onLagPassEndedForTesting(nil)
        await f.adapter.stopSyncLagTimer()
    }

    // The hook is DEBUG-only (`lagWakeAfterStopForTesting`).
    @Test("A lag wake answered after its timer stopped runs no pass: nothing closes, and the stopped timer stays stopped (Review on #1231)")
    func staleWakeAfterStopRunsNoPass() async throws {
        let f = try await makeFixture()
        _ = try #require(try await f.stateFrames().first)
        // Never acked, past the ack timeout: a pass now would close the session.
        f.clock.advance(10.5)
        #expect(await f.adapter.lagWakeAfterStopForTesting(restart: false) == false)
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0, "the stale wake ran a pass")
        #expect(await !f.adapter.syncLagTimerRunningForTesting, "the stale wake re-armed a stopped timer")
        // A pass of the current epoch still decides: the session closes.
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
    }

    @Test("A lag wake answered after a stop and a new start runs no pass, and leaves the new epoch's timer alone (Review on #1231)")
    func staleWakeAfterRestartRunsNoPass() async throws {
        let f = try await makeFixture()
        _ = try #require(try await f.stateFrames().first)
        f.clock.advance(10.5)
        let before = await f.adapter.syncLagTimerEpochForTesting
        #expect(await f.adapter.lagWakeAfterStopForTesting(restart: true) == false)
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0, "the stale wake ran a pass")
        #expect(await f.adapter.syncLagTimerRunningForTesting, "the stale after-pass stopped the new epoch's timer")
        #expect(await f.adapter.syncLagTimerEpochForTesting == before + 2, "a stop and a start: two new epochs")
    }
    #endif

    @Test("Every state-update frame carries the plan's sequence, increasing per plan")
    func sequenceIncreases() async throws {
        let f = try await makeFixture()
        let first = try await f.stateFrames()
        #expect(first.map(\.op) == [1])
        try await f.bump()
        let second = try await f.stateFrames()
        #expect(second.map(\.op) == [2])
        #expect((second.first?.seq ?? 0) > (first.first?.seq ?? .max))
        try await f.bump()
        let third = try await f.stateFrames()
        #expect((third.first?.seq ?? 0) > (second.first?.seq ?? .max))
    }

    @Test("A reader acking an old value past 3 s gets an in-place resync, typed resync")
    func slowReaderResync() async throws {
        let f = try await makeFixture()
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        _ = try await f.stateFrames()
        // Acks keep coming with the firstSync's value; the diff stays unacked.
        f.clock.advance(1.5)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(1.5)
        await f.ack(firstSync.seq)
        try await f.bump()
        #expect(try await f.stateFrames().map(\.op) == [2, 2])
        f.clock.advance(0.6)
        await f.ack(firstSync.seq)
        try await f.bump()
        let resync = try await f.stateFrames()
        #expect(resync.map(\.op) == [3])
        #expect(await f.adapter.syncLagResyncs == 1)
        // Back to diffs after the snapshot is acked.
        await f.ack(try #require(resync.first).seq)
        try await f.bump()
        #expect(try await f.stateFrames().map(\.op) == [2])
    }

    @Test("Lag off (#555): a reader that never acks gets every frame, with no resync, no pending mark, no close and no lag timer")
    func lagOffMakesNoDecision() async throws {
        let on = try await makeFixture()
        _ = try await on.stateFrames()
        #expect(await on.adapter.syncLagTimerRunningForTesting, "tracking arms the timer when lag is on")

        let f = try await makeFixture(policy: .off)
        let firstSync = try #require(try await f.stateFrames().first)
        #expect(firstSync.op == 1)
        #expect(await !f.adapter.syncLagTimerRunningForTesting, "no lag timer")
        // Past every threshold without an ack: the resync (3 s), the ack timeout (10 s) and the
        // slow-consumer count, one sync at a time.
        var sequences = [firstSync.seq]
        for _ in 0..<6 {
            f.clock.advance(4)
            try await f.bump()
            let frames = try await f.stateFrames()
            #expect(frames.map(\.op) == [2], "every sync still sends its diff")
            sequences.append(contentsOf: frames.map(\.seq))
        }
        #expect(sequences == sequences.sorted() && Set(sequences).count == sequences.count, "sequencing kept")
        // The FIFO no decision reads stays bounded while acks are withheld.
        #expect(await f.adapter.syncLagUnackedCountForTesting(f.sessionID) == 1)
        // An ack still pops it, and the next sync goes on with its sequence.
        await f.ack(try #require(sequences.last))
        #expect(await f.adapter.syncLagUnackedCountForTesting(f.sessionID) == 0)
        try await f.bump()
        let afterAck = try await f.stateFrames()
        #expect(afterAck.map(\.op) == [2] && afterAck.map(\.seq).allSatisfy { $0 > sequences.last! })
        #expect(await f.adapter.syncLagUnackedCountForTesting(f.sessionID) == 1)
        // A targeted event reaches the session that never acked: nothing is dropped as lagging.
        await f.transport.clearMessages()
        await f.adapter.sendEvent(AnyServerEvent(Opcode107MessageEvent(message: "kept")), to: .client(f.clientID))
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.recordedMessages().contains { String(decoding: $0, as: UTF8.self).contains("kept") }, "the event was sent")
        #expect(await f.adapter.syncLagDroppedEvents == 0)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagResyncs == 0)
        #expect(await f.adapter.syncLagPendingMarks == 0)
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0)
        #expect(await f.adapter.syncLagSlowConsumerCloses == 0)
    }

    @Test("The standalone firstSync's commit is the attempt's initialSyncCommitted, with no flip (#555)")
    func standaloneFirstSyncCommitIsInitialSyncCommitted() async throws {
        typealias Key = TransportAdapter.JoinAttemptKey
        // Opt-in: without it the commit records nothing.
        let plain = try await makeFixture()
        #expect(try await plain.stateFrames().map(\.op) == [1])
        #if DEBUG
        #expect(await !plain.adapter.initialSyncCommittedForTesting(Key(sessionID: plain.sessionID, attempt: nil)), "not captured")
        #endif

        // The keeper has no transport here, so the join's first view is the standalone firstSync.
        let f = try await makeFixture(captureJoinCommits: true, notInTurnJoin: true)  // legacy path, removed with it in PR C (#1333)
        #expect(try await f.stateFrames().map(\.op) == [1], "the firstSync was sent")
        // The capture is DEBUG-only: outside DEBUG the hooks answer `false`.
        #if DEBUG
        #expect(await f.adapter.initialSyncCommittedForTesting(Key(sessionID: f.sessionID, attempt: nil)))
        #expect(await !f.adapter.joinFlippedForTesting(Key(sessionID: f.sessionID, attempt: nil)), "no in-turn flip")
        #expect(await !f.adapter.initialSyncCommittedForTesting(Key(sessionID: SessionID("other"), attempt: nil)))
        #endif
    }

    @Test("Silent past 3 s: frames are withheld; acks resuming bring a resync")
    func silentReaderPending() async throws {
        let f = try await makeFixture()
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        _ = try await f.stateFrames()
        f.clock.advance(3.5)
        try await f.bump()
        #expect(try await f.stateFrames().isEmpty, "pending: no frames")
        #expect(await f.adapter.syncLagPendingMarks == 1)
        try await f.bump()
        #expect(try await f.stateFrames().isEmpty)
        await f.ack(firstSync.seq)
        try await f.bump()
        #expect(try await f.stateFrames().map(\.op) == [3])
    }

    @Test("Tickless, no syncs: the timer closes a reader silent past the ack timeout")
    func timerClosesUnresponsive() async throws {
        let f = try await makeFixture()
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(9.5)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0, "within the ack timeout")
        f.clock.advance(1)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
    }

    @Test("Tickless: the timer requests a sync for a due resync; an idle land with empty FIFOs gets none")
    func timerRequestsSync() async throws {
        let f = try await makeFixture()
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        // Idle with nothing unacked, for long: a pass requests no sync.
        f.clock.advance(30)
        await f.ack(firstSync.seq)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagTimerSyncRequests == 0)
        // One frame left unacked, acks fresh, lag past 3 s: the pass requests a sync that resyncs.
        try await f.bump()
        _ = try await f.stateFrames()
        f.clock.advance(3.5)
        await f.ack(firstSync.seq)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        // The requested sync runs in a background task: wait for it, then for its frames.
        #expect(await f.adapter.waitForSyncQuiescenceForTesting())
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.syncLagResyncs == 1)
        #expect(await f.adapter.syncLagTimerSyncRequests == 1)
        #expect(try await f.stateFrames().map(\.op) == [3])
    }

    @Test("f6 (#1312 M4): a lag pass while frozen requests a sync that defers to the resume, ends nothing, and the resume sends the resync")
    func lagSyncWhileFrozenDefersToTheResume() async throws {
        // The settle runs only through the keeper's attached transport (#546 L2d-1).
        let f = try await makeFixture(keeperTransport: true)
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        // One frame left unacked, sent before the freeze; the lag isn't due yet, so the
        // freeze's settle resyncs nothing.
        try await f.bump()
        _ = try await f.stateFrames()
        let token = try await f.adapter.debugFreeze().freezeToken
        let framesFrozen = try await f.stateFrames().count

        // Frozen: the lag comes due and the pass requests a sync, whose sync phase defers.
        f.clock.advance(3.5)
        await f.ack(firstSync.seq)
        let requestsBefore = await f.adapter.syncLagTimerSyncRequests
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagTimerSyncRequests == requestsBefore + 1, "the pass didn't request a sync")
        #expect(await f.adapter.waitForSyncQuiescenceForTesting())
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(try await f.stateFrames().count == framesFrozen, "the lag sync sent frames while frozen")
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the lag sync didn't defer to the resume")
        #expect(f.keeper.failure == nil, "the lag sync's deferral ended the land")
        #expect(await f.adapter.syncLagResyncs == 0)

        _ = await f.adapter.debugResume(freezeToken: token)
        #expect(await f.adapter.waitForSyncQuiescenceForTesting())
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.syncLagResyncs == 1, "the resume didn't run the deferred sync")
        #expect(try await f.stateFrames().dropFirst(framesFrozen).map(\.op) == [3])
    }

    @Test("A pending session's targeted events are dropped and counted, not delivered later")
    func pendingDropsEvents() async throws {
        let f = try await makeFixture(binary: true)
        await f.ack(.max >> 1)
        try await f.bump()
        f.clock.advance(3.5)
        await f.transport.clearMessages()
        await f.adapter.sendEvent(AnyServerEvent(Opcode107MessageEvent(message: "lost")), to: .client(f.clientID))
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.syncLagPendingMarks == 1)
        #expect(await f.adapter.syncLagDroppedEvents >= 1)
        #expect(await f.transport.recordedMessages().isEmpty)
    }

    @Test("JSON encodings send events at emit: a pending session's are dropped and counted too")
    func pendingDropsImmediateEvents() async throws {
        let f = try await makeFixture()
        await f.ack(.max >> 1)
        try await f.bump()
        f.clock.advance(3.5)
        // The plan past 3 s with stale acks marks it pending.
        try await f.bump()
        #expect(await f.adapter.syncLagPendingMarks == 1)
        await f.transport.clearMessages()
        let droppedBefore = await f.adapter.syncLagDroppedEvents
        await f.adapter.sendEvent(AnyServerEvent(Opcode107MessageEvent(message: "lost")), to: .client(f.clientID))
        await f.adapter.sendEvent(AnyServerEvent(Opcode107MessageEvent(message: "lost too")), to: .all)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.recordedMessages().isEmpty)
        #expect(await f.adapter.syncLagDroppedEvents == droppedBefore + 2)
    }

    @Test("A player's second session supersedes the first (#531): lag tracking and the resync follow the survivor alone")
    func secondSessionSupersedesForLag() async throws {
        let f = try await makeFixture()
        let second = SessionID("sess-lag-2"), secondClient = ClientID("cli-lag-2")
        await f.adapter.onConnect(sessionID: second, clientID: secondClient)
        try await simulateRouterJoin(
            adapter: f.adapter, keeper: f.keeper, sessionID: second, clientID: secondClient, playerID: f.playerID
        )
        #expect(await f.adapter.membershipSessionIDs(for: f.playerID) == [second])
        let firstSeq = try #require(try await f.stateFrames().last).seq
        await f.ack(firstSeq, from: second)
        try await f.bump(session: second, client: secondClient)
        _ = try await f.stateFrames()
        f.clock.advance(1.5)
        await f.ack(firstSeq, from: second)
        f.clock.advance(1.8)
        await f.ack(firstSeq, from: second)
        try await f.bump(session: second, client: secondClient)
        #expect(try await f.stateFrames().map(\.op) == [3])
        #expect(await f.adapter.syncLagResyncs == 1)
        #expect(await f.adapter.syncLagResyncsAlongside == 0)
    }

    @Test("The session disconnects while the timer's sync is held: nothing is recreated, no resync")
    func disconnectDuringTimerSync() async throws {
        let f = try await makeFixture()
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) { await gate.arrive() })
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(3.5)
        await f.ack(firstSync.seq)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await gate.waitForArrivals(1))
        await f.adapter.onDisconnect(sessionID: f.sessionID, clientID: f.clientID)
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
        gate.open()
        #expect(await f.adapter.waitForSyncQuiescenceForTesting(), "the held sync ran")
        await f.adapter.syncNow()
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
        #expect(await f.adapter.syncLagResyncs == 0)
    }

    @Test("A held timer sync of an old epoch neither blocks a newer epoch's request nor clears its mark (#546 L2a)")
    func lagTimerMarkIsKeyedByEpoch() async throws {
        let f = try await makeFixture()
        // One gate per callback, by arrival: the old epoch's first, the new epoch's second.
        let oldGate = TestGate()
        let newGate = TestGate()
        let arrivals = LagArrivalCounter()
        await f.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) {
            if arrivals.next() == 0 { await oldGate.arrive() } else { await newGate.arrive() }
        })
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(3.5)
        await f.ack(firstSync.seq)
        let before = await f.adapter.syncLagTimerSyncRequests
        let lagTurnsBefore = await f.keeper.requestedSyncTurnsForTesting[.lagTimer, default: 0]
        let oldEpoch = await f.adapter.syncLagTimerEpochForTesting
        // The old epoch's request, held before its sync.
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await oldGate.waitForArrivals(1))
        // The timer restarts: a new epoch. Its pass requests although the old one is held.
        await f.adapter.stopSyncLagTimer()
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagTimerSyncRequests == before + 2, "the new epoch's pass requested")
        #expect(await newGate.waitForArrivals(1))
        // A second pass of the new epoch while its request is pending: no third request.
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagTimerSyncRequests == before + 2, "one request per epoch")
        // The old callback retires first. It must not clear the new epoch's mark: a pass now
        // still finds the new request pending.
        oldGate.open()
        let adapter = f.adapter
        let oldRetired = await withinHangBound { await adapter.waitForSyncLagTimerSyncsForTesting(epoch: oldEpoch) }
        #expect(oldRetired, "the old epoch's callback never returned")
        guard oldRetired else {
            newGate.open()
            return
        }
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagTimerSyncRequests == before + 2, "the old callback left the new mark standing")
        newGate.open()
        #expect(await f.adapter.waitForSyncQuiescenceForTesting())
        // Only the new epoch's callback ran its turn; the old one was stale.
        #expect(await f.keeper.requestedSyncTurnsForTesting[.lagTimer, default: 0] == lagTurnsBefore + 1)
    }

    @Test("A land without syncSequence: frames carry no sequence, acks are dropped, no lag state, never a resync")
    func trackingOff() async throws {
        let f = try await makeFixture(syncSequence: false)
        let messages = await f.transport.recordedMessages()
        await f.transport.clearMessages()
        let last = try #require(messages.last)
        let firstSync = try #require(try JSONSerialization.jsonObject(with: last) as? [Any])
        #expect(firstSync.first as? Int == 1)
        #expect(!(firstSync.count > 1 && firstSync[1] is NSNumber), "no sequence after the opcode")
        await f.ack(1)
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
        try await f.bump()
        f.clock.advance(30)
        try await f.bump()
        let ops = try (await f.transport.recordedMessages()).compactMap {
            (try JSONSerialization.jsonObject(with: $0) as? [Any])?.first as? Int
        }
        #expect(!ops.contains(3))
        #expect(await f.adapter.syncLagResyncs == 0)
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0)
    }

    @Test("A lag close carries the policy's close grace (#339)", arguments: [Duration.milliseconds(1500), .zero])
    func lagCloseCarriesCloseGrace(grace: Duration) async throws {
        let f = try await makeFixture()
        await f.adapter.setSyncLagPolicy(SyncLagPolicy(closeGrace: grace))
        let closed = TestGate()
        closed.open()
        await f.adapter.installHolds(HoldRegistry.at(.syncLagClosed) { await closed.arrive() })
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(10.5)
        try await f.bump()
        #expect(await closed.waitForArrivals(1), "the close Task finished")
        #expect(await f.transport.closes == [
            SessionClose(code: SessionClose.Code.unresponsive, reason: "unresponsive", closeGrace: grace),
        ])
    }

    @Test("A lag close's Task held while the same session's leave runs: one leave, nothing recreated")
    func closeTaskDuringLeave() async throws {
        let f = try await makeFixture()
        let gate = TestGate()
        let closed = TestGate()
        closed.open()
        await f.adapter.installHolds(
            HoldRegistry<TransportAdapterHoldPoint>()
                .on(.syncLagClose) { await gate.arrive() }
                .on(.syncLagClosed) { await closed.arrive() }
                .hook
        )
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(10.5)
        try await f.bump()
        #expect(await gate.waitForArrivals(1))
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
        await f.adapter.onDisconnect(sessionID: f.sessionID, clientID: f.clientID)
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
        #expect(await f.keeper.playerCount() == 0, "the leave ran once")
        gate.open()
        #expect(await closed.waitForArrivals(1), "the close Task finished")
        // A second disconnect (the transport's, after its close) changes nothing either.
        await f.adapter.onDisconnect(sessionID: f.sessionID, clientID: f.clientID)
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
        #expect(await f.keeper.playerCount() == 0)
    }

    @Test(
        "The transport profile counts what the adapter counts: resyncs, alongside, resets, pending, closes by code, dropped acks",
        arguments: [false, true]
    )
    func profileCounters(binary: Bool) async throws {
        let f = try await makeFixture(binary: binary)
        let counters = TransportProfilerCounters()
        await f.adapter.setSyncLagProfilerCountersForTesting(counters)
        // One session per player (#531): a resync never has a second session of the player to
        // go to, so `resyncsAlongside` stays 0.
        let firstSeq = try #require(try await f.stateFrames().first).seq
        await f.ack(firstSeq)
        try await f.bump()
        _ = try await f.stateFrames()
        f.clock.advance(3.3)
        await f.ack(firstSeq)
        try await f.bump()
        let resyncFrames = try await f.stateFrames().map(\.op)
        // MessagePack merges the broadcast part into an opcode 107 frame, ahead of the snapshot;
        // the key-scope reset types it as a firstSync (op 1).
        #expect(binary ? resyncFrames.sorted() == [1, 3] : resyncFrames == [3], "\(resyncFrames)")

        let resync = counters.takeAndResetSyncLag()
        #expect(resync.resyncs == 1)
        #expect(resync.resyncsAlongside == 0)
        #expect(await f.adapter.syncLagResyncsAlongside == 0)
        #expect(resync.keyScopeResets == (await f.adapter.syncLagKeyScopeResets))
        #expect(resync.keyScopeResetBytes == (await f.adapter.syncLagKeyScopeResetBytes))
        if binary {
            // MessagePack compresses dynamic keys: the resync resets the broadcast key scope once.
            #expect(resync.keyScopeResets == 1)
            #expect(resync.keyScopeResetBytes >= 1)
        }
        #expect(counters.takeAndResetSyncLag() == TransportProfilerCounters.SyncLagWindow(), "reset per window")

        // The session silent past the ack timeout: an unresponsive close, then its ack drops.
        f.clock.advance(10.5)
        try await f.bump()
        await f.ack(99)
        let closes = counters.takeAndResetSyncLag()
        #expect(closes.unresponsiveCloses == (await f.adapter.syncLagUnresponsiveCloses))
        #expect(closes.unresponsiveCloses >= 1)
        #expect(closes.slowConsumerCloses == (await f.adapter.syncLagSlowConsumerCloses))
        #expect(closes.droppedAcks == 1)
        #expect(closes.pendingMarks == (await f.adapter.syncLagPendingMarks))
    }

    @Test("After a lag close decision, the session's actions don't reach the keeper while the close is held")
    func inboundClosedAtDecision() async throws {
        let f = try await makeFixture()
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry.at(.syncLagClose) { await gate.arrive() })
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(10.5)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await gate.waitForArrivals(1))
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
        let before = await f.keeper.currentState().count
        let droppedBefore = await f.adapter.inboundDroppedForJoiningSessions
        let action = TransportMessage.action(
            requestID: "after-close",
            action: ActionEnvelope(
                typeIdentifier: String(describing: SyncLagIncrementAction.self),
                payload: AnyCodable(SyncLagIncrementAction())
            )
        )
        await f.adapter.onMessage(try JSONTransportMessageEncoder().encode(action), from: f.sessionID)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.inboundDroppedForJoiningSessions == droppedBefore + 1, "dropped at the adapter")
        #expect(await f.keeper.currentState().count == before)
        gate.open()
    }

    @Test("A join whose first view doesn't encode ends the land: 4016, never 4012, no retry (#535 row 13)", arguments: [true, false])
    func unencodableFirstViewEndsTheLand(syncSequence: Bool) async throws {
        let f = try await makeFixture(
            syncSequence: syncSequence, failViewEncode: true, keeperTransport: true
        )
        try #require(await f.keeper.waitForFailureForTesting(), "the land failed")
        await f.keeper.waitUntilDrained()
        #expect(f.keeper.failure?.kind == .syncEncode)
        #expect(try await f.stateFrames().isEmpty, "no view was sent")
        #expect(await f.transport.closes.map(\.code) == [SessionClose.Code.landFailed])
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
    }

    /// A resync due for the fixture's session: its diff unacked past 3 s while acks stay fresh.
    @discardableResult
    private func resyncDue(_ f: Fixture) async throws -> UInt64 {
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        return try await resyncDue(f, acking: firstSync.seq)
    }

    /// As above, from a session whose last ack is `acked`.
    private func resyncDue(_ f: Fixture, acking acked: UInt64) async throws -> UInt64 {
        try await f.bump()
        _ = try await f.stateFrames()
        f.clock.advance(3.5)
        await f.ack(acked)
        return acked
    }

    @Test("A resync whose view has a field whose conversion throws ends the land, naming the field (#535 rows 3, 11)")
    func throwingFieldInResyncEndsTheLand() async throws {
        let token = Int.random(in: 1 ... Int.max)
        let f = try await makeFixture(keeperTransport: true, fragileToken: token)
        _ = try await resyncDue(f)
        SyncLagFragile.trip(token)
        // A resync is due: the plan sends a full view, and meets the throw.
        try? await f.bump()
        try #require(await f.keeper.waitForFailureForTesting(), "the land failed")
        await f.keeper.waitUntilDrained()
        #expect(f.keeper.failure?.kind == .syncConversion)
        #expect(f.keeper.failure?.field == "fragile")
        #expect(try await f.stateFrames().map(\.op).contains(3) == false, "no partial snapshot")
        #expect(f.adapter.outputGate.isClosed)
        #expect(await f.transport.closes.map(\.code) == [SessionClose.Code.landFailed])
    }

    @Test("A resync snapshot that doesn't encode ends the land: no partial snapshot, 4016, never 4012 (#535 row 11)")
    func unencodableSnapshotEndsTheLand() async throws {
        // Attached: the in-turn join flips (and its lag tracking starts) in the keeper's sync turn.
        let f = try await makeFixture(keeperTransport: true)
        _ = try await resyncDue(f)
        // NaN in a map: a snapshot without it would delete `/speeds` on the client.
        try await f.setSpeed(nan: true)
        try #require(await f.keeper.waitForFailureForTesting(), "the land failed")
        await f.keeper.waitUntilDrained()
        #expect(f.keeper.failure?.kind == .syncEncode)
        #expect(try await f.stateFrames().map(\.op).contains(3) == false, "no partial snapshot")
        #expect(await f.adapter.syncLagResyncs == 0)
        #expect(await f.transport.closes.map(\.code) == [SessionClose.Code.landFailed])
    }

    @Test("The typed tables on and off: a forced resync and the cycles around it send the same frames")
    func resyncMatchesAcrossTheTablesSwitch() async throws {
        /// Every frame sent, in order: a firstSync, diffs, a resync (the snapshot, then the merged
        /// broadcast frame of a reset key scope) and the diffs after it.
        func run(syncTables: Bool) async throws -> (frames: [Data], resyncs: Int, keyScopeResets: Int) {
            let f = try await makeFixture(binary: true, syncTables: syncTables)
            var sent: [Data] = []
            func stateFrames() async throws -> [(op: Int, seq: UInt64, merged: Bool)] {
                sent += await f.transport.recordedMessages()
                return try await f.stateFrames()
            }
            let firstSync = try #require(try await stateFrames().first)
            await f.ack(firstSync.seq)
            try await f.bump()
            try await f.bump()
            _ = try await stateFrames()
            // The reader stops: it keeps acking the last sequence it applied.
            f.clock.advance(3.3)
            await f.ack(firstSync.seq)
            try await f.bump()
            let resync = try await stateFrames()
            #expect(resync.map(\.op).first == 3, "the snapshot first")
            await f.ack(try #require(resync.first).seq)
            try await f.bump()
            try await f.bump()
            _ = try await stateFrames()
            return (sent, await f.adapter.syncLagResyncs, await f.adapter.syncLagKeyScopeResets)
        }
        let on = try await run(syncTables: true)
        let off = try await run(syncTables: false)
        #expect(on.resyncs == 1)
        #expect(on.resyncs == off.resyncs)
        #expect(on.keyScopeResets == off.keyScopeResets)
        #expect(on.frames.count > 5, "frames were sent")
        #expect(on.frames == off.frames, "the same frames, in order")
    }

    @Test("MessagePack: a resynced session gets its snapshot before the merged frame; a stopped reader gets 1 resync, then 4010 about 10 s after it")
    func messagePackResyncOrderAndStoppedReader() async throws {
        let f = try await makeFixture(binary: true)
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        // The reader stops at t0: it keeps acking the last sequence it applied, as a paused
        // socket's ack timer does, and applies nothing more.
        try await f.bump()
        _ = try await f.stateFrames()
        f.clock.advance(3.3)
        await f.ack(firstSync.seq)
        try await f.bump()
        let frames = try await f.stateFrames()
        #expect(frames.map(\.op).first == 3, "the snapshot first")
        #expect(frames.count == 2 && frames[1].merged, "then the merged broadcast frame")
        #expect(Set(frames.map(\.seq)).count == 1, "both at the resync's sequence")
        #expect(await f.adapter.syncLagResyncs == 1)
        // Still reading nothing: the snapshot stays unacked while the acks stay fresh.
        var closedAt: Double?
        var elapsed = 3.3
        for _ in 0..<14 where closedAt == nil {
            f.clock.advance(1)
            elapsed += 1
            await f.ack(firstSync.seq)
            try await f.bump()
            if await f.adapter.syncLagSlowConsumerCloses == 1 { closedAt = elapsed }
        }
        #expect(await f.adapter.syncLagResyncs == 1, "exactly one resync")
        let at = try #require(closedAt, "closed with 4010")
        #expect(at > 13.3 && at <= 14.3, "about 10 s after the snapshot")
        #expect(await f.adapter.syncLagUnresponsiveCloses == 0)
    }

    @Test("A newer join of the player supersedes the tracked session: its lag state goes, the new one is tracked")
    func supersedeRemovesLagState() async throws {
        let f = try await makeFixture(keeperTransport: true)
        #expect(await f.adapter.syncLagTrackedSessionCount == 1)
        let newer = SessionID("sess-lag-new")
        await f.adapter.onConnect(sessionID: newer, clientID: ClientID("cli-lag-new"))
        _ = try #require(try await f.adapter.performJoin( // keeper-entry: allow the row's in-turn join
            playerSession: PlayerSession(playerID: f.playerID.rawValue, deviceID: "dev", metadata: [:]),
            clientID: ClientID("cli-lag-new"),
            sessionID: newer,
            authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "sync-lag-test")
        ))
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.supersededSessionCount == 1)
        #expect(await f.adapter.syncLagTrackedSessionCount == 1, "only the newer session")
        await f.ack(1)
        #expect(await f.adapter.syncLagDroppedAcks == 1, "the superseded session's ack")
    }

    @Test("Rebinding a session to another player removes its lag state")
    func rebindRemovesLagState() async throws {
        let f = try await makeFixture()
        #expect(await f.adapter.syncLagTrackedSessionCount == 1)
        await f.adapter.registerSession(sessionID: f.sessionID, clientID: f.clientID, playerID: PlayerID("other"), authInfo: nil)
        #expect(await f.adapter.syncLagTrackedSessionCount == 0)
        await f.ack(1)
        #expect(await f.adapter.syncLagDroppedAcks == 1)
    }

    /// #1105: a log handler is user code. One that calls the keeper's facade while the lag close
    /// it reports is logged must run after the sync commit, so the commit is whole: the phase's
    /// frames go out to the other session, then the refusal fails the land.
    @Test("A log handler that calls the facade runs after the sync commit: the lag close's phase sends its frames, then the land fails (#1105)")
    func lagCloseLogRunsAfterTheCommit() async throws {
        let reentry = LagLogReentry()
        let logger = Logger(label: "sync-lag-log") { _ in LagLogReentryHandler(reentry: reentry) }
        let f = try await makeFixture(keeperTransport: true, logger: logger)
        let second = SessionID("sess-lag-2"), secondClient = ClientID("cli-lag-2")
        await f.adapter.onConnect(sessionID: second, clientID: secondClient)
        try await simulateRouterJoin(
            adapter: f.adapter, keeper: f.keeper, sessionID: second, clientID: secondClient, playerID: PlayerID("player-lag-2")
        )
        let latest = try #require(try await f.stateFrames().last).seq
        await f.ack(latest)
        await f.ack(latest, from: second)
        // A frame the first session never acks: it goes silent past the ack timeout, while the
        // second keeps acking.
        try await f.bump()
        let unacked = try #require(try await f.stateFrames().last).seq
        await f.ack(unacked, from: second)
        f.clock.advance(10.5)
        await f.ack(unacked, from: second)
        let keeper = f.keeper
        reentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: a log handler run by the sync commit calls the facade, which refuses it
        let commitsBefore = await f.adapter.syncPhaseCommitsForTesting
        // The silent session's action: it still sends, it only stopped acking.
        try await f.change()
        await f.adapter.syncNow()
        let adapter = f.adapter
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() })
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
        #expect(reentry.fired == 1, "the lag close's log line didn't run the handler")
        #expect(f.keeper.failure?.kind == .keeperReentry, "\(String(describing: f.keeper.failure))")
        // The action's turn may run an in-turn sync before `syncNow`: at least one phase committed.
        #expect(await f.adapter.syncPhaseCommitsForTesting > commitsBefore, "the phase committed")
        // The commit was whole: the gate was open when its frames were enqueued. The silent
        // session is closed by that phase, so its frame newer than `unacked` went to the second.
        let sent = try await f.stateFrames()
        #expect(sent.contains { $0.seq > unacked }, "the committed phase sent no frame newer than \(unacked): the handler ran inside the commit (\(sent.map(\.seq)))")
    }

    /// #1580: one lag pass that closes several sessions decided them in the lag map's iteration
    /// order, which follows the process's hash seed. The pass decides them in session-ID order.
    /// The row reads the decision: the "Closing a lagging session" line each close writes in the
    /// pass's own segment (a timer pass has no commit, so the line is emitted at once). Each close
    /// then reaches the transport from its own task, whose arrival order is the scheduler's, so
    /// the transport is read only as a set (every session closed once). Run the row in separate processes: one
    /// process has one seed.
    @Test("One lag pass closes its unresponsive sessions in session-ID order (#1580)")
    func lagPassClosesInSessionOrder() async throws {
        let closing = LagCloseLines()
        let f = try await makeFixture(logger: Logger(label: "sync-lag-order") { _ in LagCloseLineHandler(lines: closing) })
        let others = [5, 3, 1, 4, 2].map { (SessionID("s\($0)"), ClientID("c\($0)"), PlayerID("p\($0)")) }
        for (session, client, player) in others {
            await f.adapter.onConnect(sessionID: session, clientID: client)
            try await simulateRouterJoin(adapter: f.adapter, keeper: f.keeper, sessionID: session, clientID: client, playerID: player)
        }
        try await f.bump()
        let seq = try #require(try await f.stateFrames().map(\.seq).max())
        await f.ack(seq)
        for (session, _, _) in others { await f.ack(seq, from: session) }
        try await f.bump()
        f.clock.advance(10.5)
        #expect(await f.adapter.syncLagTimerPassForTesting())
        #expect(await f.adapter.syncLagUnresponsiveCloses == 6)
        let decided = closing.sessions
        #expect(decided == ["s1", "s2", "s3", "s4", "s5", "sess-lag"], "decided \(decided)")
        // The closes reach the transport from independent tasks: wait for all six.
        if case .timedOut = await raceDeadline(testHangBound, { await f.transport.waitForCloses(6) }) {
            Issue.record("the six closes never reached the transport")
        }
        let closed = await f.transport.closedSessions.map(\.rawValue)
        #expect(closed.count == 6 && Set(closed) == Set(decided), "closed \(closed)")
    }

    @Test("Silent past the ack timeout: closed as unresponsive")
    func unresponsiveClose() async throws {
        let f = try await makeFixture()
        let firstSync = try #require(try await f.stateFrames().first)
        await f.ack(firstSync.seq)
        try await f.bump()
        f.clock.advance(10.5)
        try await f.bump()
        #expect(await f.adapter.syncLagUnresponsiveCloses == 1)
        // Its acks are ignored from now on.
        await f.ack(99)
        #expect(await f.adapter.syncLagDroppedAcks == 1)
    }
}

/// The sessions of the "Closing a lagging session" lines, in the order they were written (#1580).
private final class LagCloseLines: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    func append(_ session: String) { lock.withLock { recorded.append(session) } }
    var sessions: [String] { lock.withLock { recorded } }
}

private struct LagCloseLineHandler: LogHandler {
    let lines: LagCloseLines
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        guard message.description == "Closing a lagging session", case .string(let session)? = metadata?["sessionID"] else { return }
        lines.append(session)
    }
}

/// Numbers the arrivals at a hold, so each callback can take its own gate.
private final class LagArrivalCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count - 1
    }
}

/// Runs its armed body once, from a log handler (#1105).
private final class LagLogReentry: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?
    private var fires = 0

    func arm(_ body: @escaping @Sendable () -> Void) { lock.withLock { self.body = body } }

    func fire() {
        guard let body = lock.withLock({ () -> (@Sendable () -> Void)? in defer { self.body = nil }; return self.body }) else { return }
        lock.withLock { fires += 1 }
        body()
    }

    var fired: Int { lock.withLock { fires } }
}

/// Fires `reentry` when the adapter logs a lag close: a handler that calls the keeper's facade.
private struct LagLogReentryHandler: LogHandler {
    let reentry: LagLogReentry
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        if message.description == "Closing a lagging session" { reentry.fire() }
    }
}
