// Tests/SwiftStateTreeTests/JoinReplacedDuringOnJoinTests.swift
//
// A join whose entry is replaced or removed while its OnJoin resolvers run must not leave the
// player's lifecycle out of order (#860). The invariant: per player, the applied OnJoin and
// OnLeave inputs alternate, starting with a join, and each OnLeave follows the OnJoin of the
// entry it ends. A join's OnJoin and its entry's OnLeave are dropped as a pair when the entry
// goes before the OnJoin applied:
// - the join appends no OnJoin and throws `JoinError.superseded`;
// - the leave that removed the entry (a newer login's kick, or the session's own leave) appends
//   no OnLeave.
// A kick's leave awaits too: a third login meanwhile finds the slot empty and inserts its own
// entry. Each attempt takes an arrival token at its decision; a kicking join that resumes and
// finds a later arrival is fenced out: it throws `JoinError.superseded`, and the last login to
// arrive keeps the player (R8), whichever kick returns first (R11). A login that arrives while
// a leave of its player is in flight (the entry removed, its OnLeave not yet appended) waits for
// that leave's window to end, so its OnJoin follows the OnLeave (#943, W1-W9). The kick's leave is scoped
// by the kicked entry's generation, so it never removes a newer entry that carries the kicked
// one's IDs (R10).
// K6 (#588) turns a duplicate login into a rebind; the invariant carries over, and so does
// this suite as its regression test.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct ReplacedJoinState: StateNodeProtocol {
    /// "join:<client>" and "leave:<client>", in apply order.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct ReplacedJoinOutput: ResolverOutput {
    let value: Int
}

struct ReplacedJoinResolverFailure: Error, Equatable {}

@Payload
struct ReplacedJoinEvent: ServerEventPayload {
    let client: String
}

/// Emits `ReplacedJoinEvent` for its sender: a server event after a sequence gap (R7b).
@Payload
struct ReplacedJoinEmitAction: ActionPayload {
    typealias Response = ReplacedJoinAck
    let n: Int
}

/// Its resolver waits on gate `key` (R8, R9).
@Payload
struct ReplacedJoinGatedAction: ActionPayload {
    typealias Response = ReplacedJoinAck
    let key: Int
}

@Payload
struct ReplacedJoinAck: ResponsePayload {
    let ok: Bool
}

@PlainData
struct ReplacedJoinActionResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = ReplacedJoinOutput
    let key: Int

    func resolve(_ deps: NoServices) async throws -> ReplacedJoinOutput {
        let key = key
        await ReplacedJoinGates.gate(key).enterAndWait()
        return ReplacedJoinOutput(value: key)
    }
}

enum ReplacedJoinGates {
    private static let keys = KeyedGates(firstKey: 11_000) { WatermarkGate() }
    static func freshKey() -> Int { keys.freshKey() }
    static func gate(_ key: Int, sourceLocation: SourceLocation = #_sourceLocation) -> WatermarkGate { keys.gate(key, sourceLocation: sourceLocation) }
}

/// OnJoin's resolver: a client ID "gate-<n>" waits on gate n; "fail-<n>" waits on gate n, then
/// throws; any other client passes.
struct ReplacedJoinResolver: ContextResolver {
    typealias Output = ReplacedJoinOutput
    static func resolve(ctx: ResolverContext) async throws -> ReplacedJoinOutput {
        let client = ctx.clientID.rawValue
        for (prefix, fails) in [("gate-", false), ("fail-", true)] where client.hasPrefix(prefix) {
            guard let key = Int(client.dropFirst(prefix.count)) else { continue }
            await ReplacedJoinGates.gate(key).enterAndWait()
            if fails { throw ReplacedJoinResolverFailure() }
        }
        return ReplacedJoinOutput(value: 0)
    }
}

/// OnLeave's resolver: a leaving client "lgate-<n>" waits on gate n; any other client passes.
struct ReplacedLeaveResolver: ContextResolver {
    typealias Output = ReplacedJoinOutput
    static func resolve(ctx: ResolverContext) async throws -> ReplacedJoinOutput {
        let client = ctx.clientID.rawValue
        for (prefix, fails) in [("lgate-", false), ("lfail-", true)] where client.hasPrefix(prefix) {
            guard let key = Int(client.dropFirst(prefix.count)) else { continue }
            await ReplacedJoinGates.gate(key).enterAndWait()
            if fails { throw ReplacedJoinResolverFailure() }
        }
        return ReplacedJoinOutput(value: 0)
    }
}

private func makeDefinition(tick: Bool) -> LandDefinition<ReplacedJoinState> {
    if tick {
        return Land("replaced-join", using: ReplacedJoinState.self) {
            ServerEvents { Register(ReplacedJoinEvent.self) }
            Rules {
                OnJoin(resolvers: ReplacedJoinResolver.self) { state, _, ctx in
                    state.log.append("join:\(ctx.clientID.rawValue)")
                }
                OnLeave(resolvers: ReplacedLeaveResolver.self) { state, _, ctx in
                    state.log.append("leave:\(ctx.clientID.rawValue)")
                }
                HandleAction(ReplacedJoinEmitAction.self) { state, action, ctx in
                    state.log.append("emit:\(action.n)")
                    ctx.emitEvent(ReplacedJoinEvent(client: ctx.clientID.rawValue), to: .all)
                    return ReplacedJoinAck(ok: true)
                }
                HandleAction(ReplacedJoinGatedAction.self).prepare { _, action, _ in ReplacedJoinActionResolver(key: action.key) } apply: {
                    state, action, _, _ in
                    state.log.append("action:\(action.key)")
                    return ReplacedJoinAck(ok: true)
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
    return Land("replaced-join", using: ReplacedJoinState.self) {
        ServerEvents { Register(ReplacedJoinEvent.self) }
        Rules {
            OnJoin(resolvers: ReplacedJoinResolver.self) { state, _, ctx in
                state.log.append("join:\(ctx.clientID.rawValue)")
            }
            OnLeave(resolvers: ReplacedLeaveResolver.self) { state, _, ctx in
                state.log.append("leave:\(ctx.clientID.rawValue)")
            }
            HandleAction(ReplacedJoinEmitAction.self) { state, action, ctx in
                state.log.append("emit:\(action.n)")
                ctx.emitEvent(ReplacedJoinEvent(client: ctx.clientID.rawValue), to: .all)
                return ReplacedJoinAck(ok: true)
            }
            HandleAction(ReplacedJoinGatedAction.self).prepare { _, action, _ in ReplacedJoinActionResolver(key: action.key) } apply: {
                state, action, _, _ in
                state.log.append("action:\(action.key)")
                return ReplacedJoinAck(ok: true)
            }
        }
    }
}

/// One keeper and one player, joined through the reporting path (`join(session:)`) or the
/// `join(playerID:)` overload.
private struct ReplacedJoinFixture {
    let keeper: LandKeeper<ReplacedJoinState>
    let tick: Bool
    let reporting: Bool
    let player = PlayerID("p1")

    init(tick: Bool, reporting: Bool, recording: Bool = false) async {
        self.tick = tick
        self.reporting = reporting
        keeper = LandKeeper<ReplacedJoinState>(
            definition: makeDefinition(tick: tick),
            initialState: ReplacedJoinState(),
            enableLiveStateHashRecording: recording,
            autoStartLoops: false,
            landID: "replaced-join:local"
        )
        if recording, let recorder = await keeper.getReevaluationRecorder() {
            await recorder.setMetadata(ReevaluationRecordMetadata(
                landID: "replaced-join:local",
                landType: "replaced-join",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                metadata: [:],
                landDefinitionID: "replaced-join",
                rngSeed: DeterministicSeed.fromLandID("replaced-join:local"),
                version: ReevaluationRecordVersion.current
            ))
        }
    }

    func join(_ client: ClientID, _ session: SessionID) async throws {
        if reporting {
            _ = try await keeper.join(session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                                      clientID: client, sessionID: session, services: LandServices())
        } else {
            try await keeper.join(playerID: player, clientID: client, sessionID: session)
        }
    }

    /// A join that kicks an entry whose OnLeave is queued, or that finds a leave in flight, is
    /// answered only after that leave's input applied (#1097 step 6): on a tick land the test
    /// steps that tick. On a tickless land the leave applies in its own input turn.
    func joinStepping(_ client: ClientID, _ session: SessionID) async throws {
        guard tick else { return try await join(client, session) }
        try await joinSteppingTicks(keeper) { try await self.join(client, session) }
    }

    /// A stepper for joins that will wait for a leave's apply, made before the test releases
    /// that leave; nil on a tickless land, where nothing is stepped.
    func stepper() async -> JoinTickStepper<ReplacedJoinState>? {
        tick ? await JoinTickStepper(keeper) : nil
    }

    /// The join in a task; its error, or nil when it returned.
    func joinInTask(_ client: ClientID, _ session: SessionID) -> Task<(any Error)?, Never> {
        Task {
            do { try await join(client, session); return nil } catch { return error }
        }
    }

    /// A tick land applies its pending inputs in a tick; a tickless land already has.
    func settle() async {
        if tick { await keeper.stepTickOnce() }
    }

    var log: [String] {
        get async { await keeper.currentState().log }
    }

    /// Submits a gated action for the player's `client`; its sequence, or nil (recorded) when it
    /// isn't a pending job.
    func submitGated(_ key: Int, client: ClientID, session: SessionID, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Int64? {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: ReplacedJoinGatedAction.self),
            payload: AnyCodable(ReplacedJoinGatedAction(key: key))
        )
        let submission = try await keeper.submitAction(envelope, playerID: player, clientID: client, sessionID: session)
        guard case .pending(let sequence) = submission else {
            Issue.record("Expected a pending job, got \(submission)", sourceLocation: sourceLocation)
            return nil
        }
        return sequence
    }

    /// The emitting action, from the player's `client`.
    func emit(_ n: Int, client: ClientID, session: SessionID) async throws {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: ReplacedJoinEmitAction.self),
            payload: AnyCodable(ReplacedJoinEmitAction(n: n))
        )
        _ = try await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
    }
}

/// The task's value once it ends, or nil when it doesn't end within the hang bound. The wait is
/// on an event the task's end appends, not on `task.value`: a task group's bound
/// (`withinHangBound`) can't end an await of a task that never returns, since the group waits
/// for every child.
private func valueWithinHangBound<T: Sendable>(_ task: Task<T, Never>) async -> T? {
    let ended = EventLog()
    Task {
        _ = await task.value
        ended.append("ended")
    }
    guard await ended.waitFor("ended") else { return nil }
    return await task.value
}

/// Whether the action's outcome is a rejection, read without waiting on a held resolver: call
/// it once the slot is filled.
private func isRejected(_ keeper: LandKeeper<ReplacedJoinState>, _ sequence: Int64) async -> Bool {
    do {
        _ = try await keeper.awaitActionResult(sequence: sequence)
        return false
    } catch {
        return true
    }
}

private func tempRecordPath(_ name: String) -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("replaced-join-\(name)-\(UUID().uuidString).json")
        .path
}

private func isSuperseded(_ error: (any Error)?) -> Bool {
    if case .superseded? = error as? JoinError { return true }
    return false
}

/// Whether `error` is the resolver's own failure, as the executor reports it.
private func isResolverFailure(_ error: (any Error)?) -> Bool {
    guard case let .resolverFailed(_, underlying)? = error as? ResolverExecutionError else { return false }
    return underlying is ReplacedJoinResolverFailure
}

private func describe(_ error: (any Error)?) -> String {
    error.map { "threw \($0)" } ?? "returned"
}

// Drive path only, until F2 deletes it: these cases hold OnJoin's resolvers after the entry's
// insert, which the join flow doesn't have (CanJoin's and OnJoin's resolvers run as one merged
// run before the commit, #954 5c). `JoinReplacedDuringResolveFlowTests` below holds #860's
// invariant on the flow.
@Suite("A join replaced or removed during its OnJoin resolvers (#860)", .timeLimit(.minutes(1)), .resolverDeadlinesOff,
       .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: OnJoin's resolvers run after the insert only there"))
struct JoinReplacedDuringOnJoinTests {
    @Test("R1: a second login during A's OnJoin resolvers: A's OnJoin and the kick's OnLeave are both dropped", arguments: [false, true], [false, true])
    func replacedJoinDropsThePair(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), clientB = ClientID("c-b")

        // A: inserted, its OnJoin resolver held.
        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }

        // B: a second login of the same player kicks A's entry and inserts its own.
        try await f.join(clientB, SessionID("s-b"))

        // A's resolver ends; A's join finds its entry gone.
        gate.release()
        let errorA = await joinA.value
        await f.settle()

        let log = await f.log
        #expect(log == ["join:\(clientB.rawValue)"], "tick=\(tick) reporting=\(reporting): log \(log), A's join \(describe(errorA))")
        #expect(isSuperseded(errorA), "A's join \(describe(errorA))")
        #expect(await f.keeper.playerCount() == 1)
    }

    @Test("R2: A's own leave during its OnJoin resolvers: nothing applies, and the land is empty", arguments: [false, true], [false, true])
    func leaveDuringOnJoinDropsThePair(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), sessionA = SessionID("s-a")

        let joinA = f.joinInTask(clientA, sessionA)
        guard await gate.waitUntilEntered() else { return }

        // The session disconnects while its OnJoin resolvers run.
        try await f.keeper.leave(playerID: f.player, clientID: clientA, sessionID: sessionA)

        gate.release()
        let errorA = await joinA.value
        await f.settle()

        let log = await f.log
        #expect(log == [], "tick=\(tick) reporting=\(reporting): log \(log), A's join \(describe(errorA))")
        #expect(isSuperseded(errorA), "A's join \(describe(errorA))")
        #expect(await f.keeper.playerCount() == 0)
    }

    @Test("R3: a join with OnJoin resolvers and nothing in between applies its OnJoin and returns", arguments: [false, true], [false, true])
    func uncontendedJoinApplies(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)")

        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        gate.release()
        let errorA = await joinA.value
        await f.settle()

        #expect(errorA == nil, "A's join \(describe(errorA))")
        #expect(await f.log == ["join:\(clientA.rawValue)"])
        #expect(await f.keeper.playerCount() == 1)
    }

    @Test("R4: a second login after A's OnJoin was appended kicks A as before: join A, leave A, join B", arguments: [false, true], [false, true])
    func kickAfterOnJoinIsUnchanged(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), clientB = ClientID("c-b")

        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        gate.release()
        let errorA = await joinA.value
        #expect(errorA == nil, "A's join \(describe(errorA))")
        await f.settle()

        try await f.joinStepping(clientB, SessionID("s-b"))
        await f.settle()

        #expect(await f.log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientB.rawValue)"])
    }

    @Test("R5: tick land, a tick between the kick and A's append: the tick applies only B's join, and A's join stays dropped", arguments: [false, true])
    func tickBetweenKickAndAppend(reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: true, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), clientB = ClientID("c-b")

        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        try await f.join(clientB, SessionID("s-b"))

        // A tick runs before A's resolvers end: it applies what the kick and B appended.
        await f.keeper.stepTickOnce()
        #expect(await f.log == ["join:\(clientB.rawValue)"], "the kick appended an OnLeave for an entry whose OnJoin never applied")

        gate.release()
        let errorA = await joinA.value
        await f.keeper.stepTickOnce()

        let log = await f.log
        #expect(log == ["join:\(clientB.rawValue)"], "reporting=\(reporting): log \(log), A's join \(describe(errorA))")
        #expect(isSuperseded(errorA), "A's join \(describe(errorA))")
    }

    @Test("R6: A's OnJoin resolvers throw after the kick: A's join fails with their error, and B's entry is untouched", arguments: [false, true], [false, true])
    func resolverFailureAfterKick(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("fail-\(key)"), clientB = ClientID("c-b"), sessionB = SessionID("s-b")

        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        try await f.join(clientB, sessionB)

        // A's resolver throws: its failure path removes only its own entry, which is gone.
        gate.release()
        let errorA = await joinA.value
        await f.settle()

        let log = await f.log
        #expect(log == ["join:\(clientB.rawValue)"], "tick=\(tick) reporting=\(reporting): log \(log), A's join \(describe(errorA))")
        #expect(isResolverFailure(errorA), "A's join \(describe(errorA))")
        #expect(await f.keeper.playerCount() == 1)

        // B's entry is the player's: B's own leave applies.
        try await f.keeper.leave(playerID: f.player, clientID: clientB, sessionID: sessionB)
        await f.settle()
        #expect(await f.log == ["join:\(clientB.rawValue)", "leave:\(clientB.rawValue)"])
    }

    @Test("R7: the kick's skipped OnLeave takes no sequence; A's dropped OnJoin leaves a one-number gap", arguments: [false, true])
    func skippedLeaveTakesNoSequence(tick: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: true, recording: true)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), clientB = ClientID("c-b")

        // An anchor: another player's join, recorded with sequence x.
        try await f.keeper.join(playerID: PlayerID("p0"), clientID: ClientID("c-0"), sessionID: SessionID("s-0"))
        await f.settle()

        // A takes x + 1 at its insert; B's kick of A must take none; B takes x + 2.
        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        try await f.join(clientB, SessionID("s-b"))
        gate.release()
        _ = await joinA.value
        await f.settle()

        let recorder = try #require(await f.keeper.getReevaluationRecorder())
        let sequences = await recorder.getAllFrames().flatMap { $0.lifecycleEvents.map(\.sequence) }
        let anchor = try #require(sequences.first)
        #expect(sequences == [anchor, anchor + 2], "tick=\(tick): recorded lifecycle sequences \(sequences)")
    }

    @Test("R4b: tick land, a second login after A's append but before the tick applies it: join A, leave A, join B", arguments: [false, true])
    func kickBetweenAppendAndApply(reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: true, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), clientB = ClientID("c-b")

        // A's resolvers end and its OnJoin is appended; no tick has applied it yet.
        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        gate.release()
        let errorA = await joinA.value
        #expect(errorA == nil, "A's join \(describe(errorA))")
        #expect(await f.log == [])

        // The append cleared A's pending mark: the kick appends A's OnLeave behind its OnJoin.
        // B is answered after the tick that applies both (#1097 step 6).
        try await f.joinStepping(clientB, SessionID("s-b"))
        await f.settle()

        let log = await f.log
        #expect(log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientB.rawValue)"], "reporting=\(reporting): log \(log)")
    }

    @Test("R7b: R1's shape replays: the gaps are stepped over, a later event keeps its sequence, and every state hash matches", arguments: [false, true])
    func replacedJoinReplays(tick: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: true, recording: true)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), clientB = ClientID("c-b"), sessionB = SessionID("s-b")
        let path = tempRecordPath("r7b")
        defer { try? FileManager.default.removeItem(atPath: path) }

        let joinA = f.joinInTask(clientA, SessionID("s-a"))
        guard await gate.waitUntilEntered() else { return }
        try await f.join(clientB, sessionB)
        gate.release()
        #expect(isSuperseded(await joinA.value))
        await f.settle()
        // After A's dropped OnJoin: an event that takes the next sequence.
        try await f.emit(1, client: clientB, session: sessionB)
        await f.settle()
        #expect(await f.log == ["join:\(clientB.rawValue)", "emit:1"])

        let recorder = try #require(await f.keeper.getReevaluationRecorder())
        let recordedEvents = await recorder.getAllFrames().flatMap(\.serverEvents)
        #expect(recordedEvents.count == 1, "tick=\(tick): recorded events \(recordedEvents)")
        try await recorder.save(to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeDefinition(tick: tick),
            initialState: ReplacedJoinState(),
            recordFilePath: path
        )
        #expect(result.serverEventVerification == .passed, "tick=\(tick): \(result.serverEventMismatches)")
        #expect(result.recordedPassMismatches.isEmpty, "tick=\(tick): \(result.recordedPassMismatches)")
        // A tick land records a state hash per tick; a tickless land's passes are checked
        // through `recordedPassMismatches` above.
        if tick { #expect(!result.recordedStateHashes.isEmpty) }
        for (tickId, recorded) in result.recordedStateHashes {
            #expect(result.tickHashes[tickId] == recorded, "tick=\(tick): state hash of tick \(tickId)")
        }
    }

    @Test("R8: a third login during the kick's OnLeave resolvers waits for the kick's leave (#943), and the kicking join is fenced out: join A, leave A, join C", arguments: [false, true], [false, true])
    func thirdLoginDuringTheKickFencesTheKickerOut(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let leaveKey = ReplacedJoinGates.freshKey()
        let leaveGate = ReplacedJoinGates.gate(leaveKey)
        defer { leaveGate.release() }
        let clientA = ClientID("lgate-\(leaveKey)"), clientB = ClientID("c-b"), clientC = ClientID("c-c")
        let sessionC = SessionID("s-c")
        let keeper = f.keeper, player = f.player

        try await f.join(clientA, SessionID("s-a"))
        await f.settle()

        // B kicks A: A's entry goes, and B waits in A's OnLeave resolvers.
        let joinB = f.joinInTask(clientB, SessionID("s-b"))
        guard await leaveGate.waitUntilEntered() else { return }
        // C finds A's leave in flight and waits for it, instead of inserting into the empty slot.
        let joinC = f.joinInTask(clientC, sessionC)
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }) else {
            Issue.record("tick=\(tick) reporting=\(reporting): C never waited for A's leave")
            return
        }
        #expect(await keeper.playerCount() == 0)

        // A's OnLeave is appended, and B's kick returns: C arrived later, so B is refused. C
        // resumes once that OnLeave applied (#1097 step 6), and joins. The OnLeave comes before
        // C's OnJoin (#943).
        let stepper = await f.stepper()
        leaveGate.release()
        try await stepper?.step(untilAnswered: 2)
        guard let errorB = await valueWithinHangBound(joinB), let errorC = await valueWithinHangBound(joinC) else {
            Issue.record("tick=\(tick) reporting=\(reporting): a join didn't end")
            return
        }
        #expect(isSuperseded(errorB), "B's join \(describe(errorB))")
        #expect(errorC == nil, "C's join \(describe(errorC))")
        await f.settle()
        let log = await f.log
        #expect(log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientC.rawValue)"], "tick=\(tick) reporting=\(reporting): log \(log)")
        #expect(await keeper.playerCount() == 1)

        // C's entry joined: its own leave applies.
        try await keeper.leave(playerID: player, clientID: clientC, sessionID: sessionC)
        await f.settle()
        #expect(await f.log.last == "leave:\(clientC.rawValue)")
        #expect(await keeper.leavesInFlightForTesting().isEmpty)
        #expect(await keeper.latestJoinArrivalsForTesting().isEmpty)
    }

    @Test("R11: the last of four logins wins: B kicks A, and C and D arrive during the kick and wait for its leave (#943)", arguments: [false, true], [false, true])
    func lastArrivalWinsAcrossTwoKicks(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let leaveAKey = ReplacedJoinGates.freshKey()
        let leaveAGate = ReplacedJoinGates.gate(leaveAKey)
        defer { leaveAGate.release() }
        let clientA = ClientID("lgate-\(leaveAKey)"), clientB = ClientID("c-b")
        let clientC = ClientID("c-c"), clientD = ClientID("c-d")
        let keeper = f.keeper, player = f.player
        let label = "tick=\(tick) reporting=\(reporting)"

        try await f.join(clientA, SessionID("s-a"))
        await f.settle()

        // B kicks A, and waits in A's OnLeave resolvers; C, then D, wait for that leave.
        let joinB = f.joinInTask(clientB, SessionID("s-b"))
        guard await leaveAGate.waitUntilEntered("A's OnLeave") else { return }
        let joinC = f.joinInTask(clientC, SessionID("s-c"))
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }) else {
            Issue.record("\(label): C never waited")
            return
        }
        let joinD = f.joinInTask(clientD, SessionID("s-d"))
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 2) }) else {
            Issue.record("\(label): D never waited")
            return
        }

        // A's leave ends: all three resume, and only D, the latest arrival, inserts.
        let stepper = await f.stepper()
        leaveAGate.release()
        try await stepper?.step(untilAnswered: 3)
        guard let errorB = await valueWithinHangBound(joinB),
              let errorC = await valueWithinHangBound(joinC),
              let errorD = await valueWithinHangBound(joinD) else {
            Issue.record("\(label): a join didn't end")
            return
        }
        #expect(isSuperseded(errorB), "\(label): B's join \(describe(errorB))")
        #expect(isSuperseded(errorC), "\(label): C's join \(describe(errorC))")
        #expect(errorD == nil, "\(label): D's join \(describe(errorD))")
        await f.settle()
        let log = await f.log
        #expect(log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientD.rawValue)"], "\(label): log \(log)")
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.latestJoinArrivalsForTesting().isEmpty, "every attempt removed its token")
        #expect(await keeper.leaveEndWaiterCountForTesting(player) == 0)
    }

    @Test("R13: a drain while the kicking join waits in its kick and a later login waits for that leave: both are told the land is shutting down, not superseded", arguments: [false, true], [false, true])
    func drainDuringTheKickAnswersShuttingDown(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let leaveKey = ReplacedJoinGates.freshKey()
        let leaveGate = ReplacedJoinGates.gate(leaveKey)
        defer { leaveGate.release() }
        let clientA = ClientID("lgate-\(leaveKey)")
        let keeper = f.keeper, player = f.player

        try await f.join(clientA, SessionID("s-a"))
        await f.settle()
        // B kicks A, and waits in A's OnLeave resolvers; C waits for that leave. B's token is
        // stale from C's arrival on.
        let joinB = f.joinInTask(ClientID("c-b"), SessionID("s-b"))
        guard await leaveGate.waitUntilEntered("A's OnLeave") else { return }
        let joinC = f.joinInTask(ClientID("c-c"), SessionID("s-c"))
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }) else {
            Issue.record("C never waited for A's leave")
            return
        }

        // The land drains: its teardown ends the leave in flight, and C resumes into a draining
        // land.
        let shutdown = Task { await keeper.forceShutdown() }
        defer { shutdown.cancel() }
        guard await withinHangBound({ await keeper.waitUntilDrainStartedForTesting() }) else {
            Issue.record("the drain never started")
            return
        }
        guard let errorC = await valueWithinHangBound(joinC) else {
            Issue.record("C's join didn't end after the teardown")
            return
        }

        // The kick's leave returns during the drain: B reaches J2c with a stale token, and the
        // drain answers first.
        leaveGate.release()
        guard let errorB = await valueWithinHangBound(joinB) else {
            Issue.record("B's join didn't end")
            return
        }
        for (name, error) in [("B", errorB), ("C", errorC)] {
            var shuttingDown = false
            if case .landShuttingDown? = error as? JoinError { shuttingDown = true }
            #expect(shuttingDown, "tick=\(tick) reporting=\(reporting): \(name)'s join \(describe(error))")
        }
        // `waitUntilDrained` awaits the drain's task, which ignores cancellation: bound the wait
        // on an event its end appends, not with a task group.
        let drained = EventLog()
        Task {
            await keeper.waitUntilDrained()
            drained.append("drained")
        }
        #expect(await drained.waitFor("drained"), "the drain didn't end")
        #expect(await keeper.leavesInFlightForTesting().isEmpty)
        #expect(await keeper.leaveEndWaiterCountForTesting(player) == 0)
    }

    // MARK: - A rejoin during its player's leave (#943)

    /// W1-W6c: A's own leave, held in its OnLeave resolver (`lgate-`/`lfail-`), and C's rejoin.
    /// Returns C's task once it waits for A's leave.
    private func rejoinWaitingForTheLeave(
        _ f: ReplacedJoinFixture, clientA: ClientID, sessionA: SessionID, leaveGate: WatermarkGate,
        clientC: ClientID = ClientID("c-c"), sessionC: SessionID = SessionID("s-c")
    ) async throws -> (leave: Task<(any Error)?, Never>, joinC: Task<(any Error)?, Never>)? {
        let keeper = f.keeper, player = f.player
        try await f.join(clientA, sessionA)
        await f.settle()
        let leaveA = Task { () -> (any Error)? in
            do { try await keeper.leave(playerID: player, clientID: clientA, sessionID: sessionA); return nil } catch { return error }
        }
        guard await leaveGate.waitUntilEntered("A's OnLeave") else { return nil }
        #expect(await keeper.playerCount() == 0)
        let joinC = f.joinInTask(clientC, sessionC)
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }) else {
            Issue.record("tick=\(f.tick) reporting=\(f.reporting): C never waited for A's leave")
            return nil
        }
        return (leaveA, joinC)
    }

    @Test("W1: a rejoin during the player's own OnLeave resolvers waits for them: join A, leave A, join C (#943)", arguments: [false, true], [false, true])
    func rejoinWaitsForTheLeave(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("lgate-\(key)"), clientC = ClientID("c-c")
        guard let (leaveA, joinC) = try await rejoinWaitingForTheLeave(f, clientA: clientA, sessionA: SessionID("s-a"), leaveGate: gate) else { return }
        // C hasn't inserted while A's OnLeave is pending.
        #expect(await f.keeper.playerCount() == 0)
        #expect(await f.keeper.leavesInFlightForTesting()[f.player] != nil)

        let stepper = await f.stepper()
        gate.release()
        try await stepper?.step()
        guard let leaveError = await valueWithinHangBound(leaveA), let errorC = await valueWithinHangBound(joinC) else {
            Issue.record("tick=\(tick) reporting=\(reporting): A's leave or C's join didn't end")
            return
        }
        #expect(leaveError == nil, "A's leave \(describe(leaveError))")
        #expect(errorC == nil, "C's join \(describe(errorC))")
        await f.settle()
        let log = await f.log
        #expect(log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientC.rawValue)"], "tick=\(tick) reporting=\(reporting): log \(log)")
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.keeper.leavesInFlightForTesting().isEmpty)
        #expect(await f.keeper.leaveEndWaiterCountForTesting(f.player) == 0)
    }

    @Test("W2: two rejoins during the player's OnLeave: both wait, the later one joins and the earlier one is superseded (#943)", arguments: [false, true], [false, true])
    func twoRejoinsDuringTheLeave(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("lgate-\(key)"), clientD = ClientID("c-d")
        guard let (leaveA, joinC) = try await rejoinWaitingForTheLeave(f, clientA: clientA, sessionA: SessionID("s-a"), leaveGate: gate) else { return }
        let joinD = f.joinInTask(clientD, SessionID("s-d"))
        guard await withinHangBound({ await f.keeper.waitForLeaveEndWaitersForTesting(f.player, count: 2) }) else {
            Issue.record("tick=\(tick) reporting=\(reporting): D never waited")
            return
        }
        let stepper = await f.stepper()
        gate.release()
        try await stepper?.step(untilAnswered: 2)
        guard await valueWithinHangBound(leaveA) != nil,
              let errorC = await valueWithinHangBound(joinC),
              let errorD = await valueWithinHangBound(joinD) else {
            Issue.record("tick=\(tick) reporting=\(reporting): a call didn't end")
            return
        }
        #expect(isSuperseded(errorC), "C's join \(describe(errorC))")
        #expect(errorD == nil, "D's join \(describe(errorD))")
        await f.settle()
        let log = await f.log
        #expect(log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientD.rawValue)"], "tick=\(tick) reporting=\(reporting): log \(log)")
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.keeper.latestJoinArrivalsForTesting().isEmpty)
    }

    @Test("W4: the player's OnLeave resolvers fail while a rejoin waits: the window ends, the OnLeave is dropped and the rejoin joins (#943)", arguments: [false, true], [false, true])
    func rejoinAfterAFailedLeave(tick: Bool, reporting: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: reporting)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("lfail-\(key)"), clientC = ClientID("c-c")
        guard let (leaveA, joinC) = try await rejoinWaitingForTheLeave(f, clientA: clientA, sessionA: SessionID("s-a"), leaveGate: gate) else { return }
        gate.release()
        guard await valueWithinHangBound(leaveA) != nil, let errorC = await valueWithinHangBound(joinC) else {
            Issue.record("tick=\(tick) reporting=\(reporting): A's leave or C's join didn't end")
            return
        }
        #expect(errorC == nil, "C's join \(describe(errorC))")
        await f.settle()
        let log = await f.log
        #expect(log == ["join:\(clientA.rawValue)", "join:\(clientC.rawValue)"], "tick=\(tick) reporting=\(reporting): log \(log)")
        #expect(await f.keeper.leavesInFlightForTesting().isEmpty)
    }

    /// The core's version of W5's failure cause (K2-3; the shutdown cause is
    /// `KeeperCoreDifferentialTests.stopWhileTheRejoinWaits`): no hold, the leave's OnLeave
    /// resolver gate keeps the rejoin waiting.
    @Test("W5 on the core: a land failure while a rejoin waits for the player's leave tells the rejoin the land is shutting down before the leave's resolvers return, and the drain ends (#943)", arguments: [false, true])
    func failureWhileTheRejoinWaits(tick: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: true)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        guard let (leaveA, joinC) = try await rejoinWaitingForTheLeave(f, clientA: ClientID("lgate-\(key)"), sessionA: SessionID("s-a"), leaveGate: gate) else { return }
        await f.keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "#943", position: LandFailurePosition(stage: .syncPhase)))
        // A tick land applies the failure in its next tick.
        await f.settle()
        #expect(await f.keeper.waitForFailureForTesting(), "the failure didn't end the land")
        guard await withinHangBound({ await f.keeper.waitUntilDrainStartedForTesting() }) else {
            Issue.record("the drain never started")
            return
        }
        // The drain's teardown ends the window: C resumes before A's resolver returns.
        guard let errorC = await valueWithinHangBound(joinC) else {
            Issue.record("tick=\(tick): C's join didn't end after the teardown")
            return
        }
        var shuttingDown = false
        if case .landShuttingDown? = errorC as? JoinError { shuttingDown = true }
        #expect(shuttingDown, "tick=\(tick): C's join \(describe(errorC))")
        gate.release()
        _ = await valueWithinHangBound(leaveA)
        let drained = EventLog()
        Task {
            await f.keeper.waitUntilDrained()
            drained.append("drained")
        }
        #expect(await drained.waitFor("drained"), "the drain didn't end")
        #expect(await f.keeper.leavesInFlightForTesting().isEmpty)
        #expect(await f.keeper.leaveEndWaiterCountForTesting(f.player) == 0)
    }

    @Test("W9: W1's record replays: the recorded order is join A, leave A, join C, with no mismatch (#943)", arguments: [false, true])
    func rejoinDuringTheLeaveReplays(tick: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: true, recording: true)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("lgate-\(key)"), clientC = ClientID("c-c"), sessionC = SessionID("s-c")
        let path = tempRecordPath("w9")
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let (leaveA, joinC) = try await rejoinWaitingForTheLeave(f, clientA: clientA, sessionA: SessionID("s-a"), leaveGate: gate, clientC: clientC, sessionC: sessionC) else { return }
        let stepper = await f.stepper()
        gate.release()
        try await stepper?.step()
        guard await valueWithinHangBound(leaveA) != nil, let errorC = await valueWithinHangBound(joinC) else {
            Issue.record("tick=\(tick): A's leave or C's join didn't end")
            return
        }
        #expect(errorC == nil, "C's join \(describe(errorC))")
        await f.settle()
        try await f.emit(1, client: clientC, session: sessionC)
        await f.settle()
        #expect(await f.log == ["join:\(clientA.rawValue)", "leave:\(clientA.rawValue)", "join:\(clientC.rawValue)", "emit:1"])

        let recorder = try #require(await f.keeper.getReevaluationRecorder())
        let order = await recorder.getAllFrames().flatMap { frame in frame.lifecycleEvents.map { "\($0.kind)" } }
        #expect(order == ["join", "leave", "join"], "tick=\(tick): recorded lifecycle \(order)")
        try await recorder.save(to: path)
        let result = try await ReevaluationEngine.run(
            definition: makeDefinition(tick: tick),
            initialState: ReplacedJoinState(),
            recordFilePath: path
        )
        #expect(result.serverEventVerification == .passed, "tick=\(tick): \(result.serverEventMismatches)")
        #expect(result.recordedPassMismatches.isEmpty, "tick=\(tick): \(result.recordedPassMismatches)")
        for (tickId, recorded) in result.recordedStateHashes {
            #expect(result.tickHashes[tickId] == recorded, "tick=\(tick): state hash of tick \(tickId)")
        }
    }

    @Test("R9: A's OnJoin resolvers fail: an action submitted for A meanwhile is rejected at once, its resolver still held", arguments: [false, true])
    func failedOnJoinCancelsItsActionJobs(tick: Bool) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: true)
        let joinKey = ReplacedJoinGates.freshKey(), actionKey = ReplacedJoinGates.freshKey()
        let joinGate = ReplacedJoinGates.gate(joinKey), actionGate = ReplacedJoinGates.gate(actionKey)
        defer { joinGate.release(); actionGate.release() }
        let clientA = ClientID("fail-\(joinKey)"), sessionA = SessionID("s-a")

        let joinA = f.joinInTask(clientA, sessionA)
        guard await joinGate.waitUntilEntered() else { return }
        guard let action = try await f.submitGated(actionKey, client: clientA, session: sessionA) else { return }
        guard await actionGate.waitUntilEntered() else { return }

        // A's resolvers throw: the rollback removes A's entry and cancels its job.
        joinGate.release()
        let errorA = await joinA.value
        #expect(isResolverFailure(errorA), "A's join \(describe(errorA))")
        #expect(await f.keeper.actionSlotIsFilledForTesting(action), "the job kept its slot until its resolver ends")

        actionGate.release()
        #expect(await isRejected(f.keeper, action))
        await f.keeper.waitForActionJobsForTesting()
        #expect(await f.keeper.actionJobCountsForTesting().jobs == 0)
        await f.settle()
        #expect(await f.log == [])
    }

    @Test("A drain start clears players and the player services in its own segment, while OnJoin's resolvers are still held (Review on #966)", arguments: [false, true], ["failLand", "forceShutdown"])
    func drainStartClearsWhileOnJoinIsHeld(tick: Bool, start: String) async throws {
        let f = await ReplacedJoinFixture(tick: tick, reporting: true)
        let key = ReplacedJoinGates.freshKey()
        let gate = ReplacedJoinGates.gate(key)
        defer { gate.release() }
        let clientA = ClientID("gate-\(key)"), sessionA = SessionID("s-a")

        let joinA = f.joinInTask(clientA, sessionA)
        guard await gate.waitUntilEntered() else { return }
        #expect(await f.keeper.playerCount() == 1, "the entry is in before the drain")
        var stop: Task<Void, Never>?
        if start == "failLand" {
            await f.keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        } else {
            let keeper = f.keeper
            stop = Task { await keeper.forceShutdown() }
        }
        #expect(await withinHangBound { await f.keeper.waitUntilDrainStartedForTesting() }, "\(start): the drain never started")
        // Before the release: the segment that set the flag cleared both (a mutant dropping either
        // clear fails here, not after the join returns).
        #expect(await f.keeper.playerCount() == 0, "\(start): players left at the drain start")
        #expect(await f.keeper.playerServiceGenerationsForTesting().services.isEmpty, "\(start): services left at the drain start")

        gate.release()
        // The join's answer, tick and tickless, both causes (#1278 F-b): main tells a join whose
        // OnJoin resolvers run when the land ends that the land shuts down. The row that showed
        // a link index alone isn't the place (`FlowPlace`).
        let answerA = await joinA.value
        var shuttingDown = false
        if case .landShuttingDown? = answerA as? JoinError { shuttingDown = true }
        #expect(shuttingDown, "tick=\(tick) \(start): A's join \(describe(answerA))")
        await stop?.value
        #expect(await f.keeper.playerCount() == 0)
    }
}

// MARK: - The join flow (#954 5c)

/// #860's invariant, per player: the applied OnJoin and OnLeave inputs alternate, starting with
/// a join, and each OnLeave ends the entry whose OnJoin came before it. The land's log holds one
/// player's entries here, so the log itself must alternate.
private func expectAlternates(_ log: [String], sourceLocation: SourceLocation = #_sourceLocation) {
    var joined: String?
    for entry in log {
        if entry.hasPrefix("join:") {
            #expect(joined == nil, "an OnJoin while \(joined ?? "") was joined: \(log)", sourceLocation: sourceLocation)
            joined = String(entry.dropFirst("join:".count))
        } else if entry.hasPrefix("leave:") {
            let client = String(entry.dropFirst("leave:".count))
            #expect(joined == client, "an OnLeave of \(client) while \(joined ?? "nobody") was joined: \(log)", sourceLocation: sourceLocation)
            joined = nil
        }
    }
}

/// The join's refusal, or nil when it was admitted.
private func refusal(_ land: KeeperTestHarness<ReplacedJoinState>, _ call: HarnessCall<JoinDecision>) async -> (any Error)? {
    do {
        _ = try await land.reply(of: call)
        return nil
    } catch {
        return error
    }
}

/// On the join flow a join's CanJoin and OnJoin resolvers run as one merged run before the
/// commit, which the harness holds as `.canJoin` (#954 F-d); the entry is inserted at the
/// commit, after it. A login that arrives while an earlier one's run is held supersedes it: the
/// earlier join applies no OnJoin and throws `JoinError.superseded`, the last to arrive keeps
/// the player (R8), and the player's OnJoin and OnLeave still alternate.
@Suite("A join superseded during its merged resolver run, on the join flow (#860, #954 5c)", .timeLimit(.minutes(1)),
       .enabled(if: KeeperJoinPath.current == .flow, "the join flow's cases"),
       .disabled("KeeperJoinFlow.swift:545 fatal error on a second login during a held merged run; Code-1, #954 F1"))
struct JoinReplacedDuringResolveFlowTests {
    private func makeLand(tick: Bool) async throws -> KeeperTestHarness<ReplacedJoinState> {
        try await KeeperTestHarness(makeDefinition(tick: tick), initialState: ReplacedJoinState(),
                                    landID: "replaced-join-flow:\(tick ? "tick" : "tickless"):\(UUID().uuidString)")
    }

    @Test("F1: a second login while the first's merged run is held: the first is superseded with no OnJoin, the second joins", arguments: [false, true])
    func secondLoginSupersedesTheHeldFirst(tick: Bool) async throws {
        let land = try await makeLand(tick: tick)
        land.hold(.canJoin)
        let first = land.begin(join: "p1", client: "a", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().heldRuns == 1, "the first join's merged run is held")
        let second = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        await land.release(.canJoin)

        let firstRefusal = await refusal(land, first)
        #expect(isSuperseded(firstRefusal), "the first login: \(describe(firstRefusal))")
        let secondRefusal = await refusal(land, second)
        #expect(secondRefusal == nil, "the second login: \(describe(secondRefusal))")
        let log = try await land.state.log
        #expect(log == ["join:b"], "only the last login's OnJoin applied")
        expectAlternates(log)
        #expect(await land.keeper.playerCount() == 1)
        try await land.finish()
    }

    @Test("F2: a joined player logs in twice more while the first relogin's run is held: the last login keeps the player, and OnJoin and OnLeave alternate", arguments: [false, true])
    func lastOfTwoReloginsKeepsThePlayer(tick: Bool) async throws {
        let land = try await makeLand(tick: tick)
        _ = try await land.join("p1", client: "a", verified: true)
        land.hold(.canJoin)
        let relogin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        let last = land.begin(join: "p1", client: "c", verified: true)
        #expect(await land.settle() == .settled)
        await land.release(.canJoin)

        let reloginRefusal = await refusal(land, relogin)
        #expect(isSuperseded(reloginRefusal), "the first relogin: \(describe(reloginRefusal))")
        let lastRefusal = await refusal(land, last)
        #expect(lastRefusal == nil, "the last login: \(describe(lastRefusal))")
        let log = try await land.state.log
        #expect(log.first == "join:a" && log.last == "join:c", "\(log)")
        #expect(!log.contains("join:b"), "the superseded relogin applied an OnJoin: \(log)")
        expectAlternates(log)
        #expect(await land.keeper.playerCount() == 1)
        try await land.finish()
    }

    /// The flow's side of KeeperPlayerServices' `newerEntrySurvivesOlderRollback` (drive only):
    /// the superseded join leaves no services behind, and the last login's services are the
    /// entry's own, of the same generation as its player entry.
    @Test("F3: after the supersede, the player's services are the last login's entry's", arguments: [false, true])
    func lastLoginKeepsItsServices(tick: Bool) async throws {
        let land = try await makeLand(tick: tick)
        land.hold(.canJoin)
        let first = land.begin(join: "p1", client: "a", verified: true)
        #expect(await land.settle() == .settled)
        let second = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        await land.release(.canJoin)
        _ = await refusal(land, first)
        let secondRefusal = await refusal(land, second)
        #expect(secondRefusal == nil, "the second login: \(describe(secondRefusal))")

        let generations = await land.keeper.playerServiceGenerationsForTesting()
        let player = PlayerID("p1")
        let services = try #require(generations.services[player], "the joined player has no services")
        #expect(services == generations.players[player], "the services aren't the entry's: \(generations)")
        #expect(generations.services.count == 1, "the superseded join left services behind: \(generations)")
        try await land.finish()
    }
}
