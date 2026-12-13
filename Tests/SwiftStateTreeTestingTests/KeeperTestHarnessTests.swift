// Tests/SwiftStateTreeTestingTests/KeeperTestHarnessTests.swift
//
// The keeper's test harness (#1136): settle, check, step. Each case forces its interleaving with
// a gate, never with time: the only durations here are hang bounds, which a passing run never
// waits out.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct RigState: StateNodeProtocol {
    /// What each join's OnJoin loaded from the store, "<player>:<client>=<value>", in order.
    @Sync(.broadcast)
    var loaded: [String] = []

    public init() {}
}

@PlainData
struct RigValue: ResolverOutput {
    let value: String
}

/// One land's fake store. The OnLeave resolver's save waits on `gate` (open unless a test
/// replaces it), then writes; the OnJoin resolver reads. Each save notes whether a resolver
/// deadline was in effect for it.
final class RigStore: @unchecked Sendable {
    private let lock = NSLock()
    private var currentGate: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()
    private var saved: [String: String] = [:]
    private var readLog: [String] = []
    private var deadlines: [Bool] = []
    private var actionDeadlines: [Bool] = []
    private var initDeadlines: [Bool] = []

    var gate: TestGate {
        get { lock.withLock { currentGate } }
        set { lock.withLock { currentGate = newValue } }
    }

    func save(_ player: String, _ value: String, deadlineArmed: Bool) {
        lock.withLock {
            saved[player] = value
            deadlines.append(deadlineArmed)
        }
    }

    func load(_ player: String, by client: String) -> String {
        lock.withLock {
            let value = saved[player] ?? "none"
            readLog.append("\(player):\(client)=\(value)")
            return value
        }
    }

    var reads: [String] { lock.withLock { readLog } }
    /// Per save: whether a resolver deadline was armed for its run.
    var deadlinesArmed: [Bool] { lock.withLock { deadlines } }
    func noteInitDeadline(armed: Bool) { lock.withLock { initDeadlines.append(armed) } }
    /// Per initialization run: whether its deadline was armed.
    var initDeadlinesArmed: [Bool] { lock.withLock { initDeadlines } }
    func noteActionDeadline(armed: Bool) { lock.withLock { actionDeadlines.append(armed) } }
    /// Per `RigPing`: whether a resolver deadline was armed for its job.
    var actionDeadlinesArmed: [Bool] { lock.withLock { actionDeadlines } }
}

enum RigStores {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stores: [String: RigStore] = [:]

    static func store(for landID: String) -> RigStore {
        lock.withLock {
            if let store = stores[landID] { return store }
            let store = RigStore()
            stores[landID] = store
            return store
        }
    }
}

/// The old session's save: waits on the store's gate, then writes the leaving session's mark.
struct RigSaveResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue {
        let store = RigStores.store(for: ctx.landID)
        let deadlineArmed = ResolverDeadline.current(for: .onLeave) != nil
        await store.gate.arrive()
        let mark = "saved-by-\(ctx.clientID.rawValue)"
        store.save(ctx.playerID.rawValue, mark, deadlineArmed: deadlineArmed)
        return RigValue(value: mark)
    }
}

/// The new session's load: reads the store as it stands when the resolver runs.
struct RigLoadResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue {
        let store = RigStores.store(for: ctx.landID)
        return RigValue(value: store.load(ctx.playerID.rawValue, by: ctx.clientID.rawValue))
    }
}

/// An action whose resolver notes whether a deadline was armed for its job.
@Payload
struct RigPing: ActionPayload {
    typealias Response = DetAck
    let land: String
}

@PlainData
struct RigDeadlineProbe: Resolver {
    typealias Dependencies = NoServices
    let land: String

    func resolve(_ deps: NoServices) async throws -> DetFetchOutput {
        RigStores.store(for: land).noteActionDeadline(armed: ResolverDeadline.current(for: .action) != nil)
        return DetFetchOutput(value: 1)
    }
}

/// CanJoin's resolver: nothing to read, a run for the CanJoin hold to park.
struct RigAdmitResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue { RigValue(value: "ok") }
}

/// OnInitialize's resolver: notes whether the initialization's deadline was armed, then fails
/// when told to.
@PlainData
struct RigInitProbe: Resolver {
    typealias Dependencies = NoServices
    let land: String
    let fails: Bool

    func resolve(_ deps: NoServices) async throws -> DetFetchOutput {
        // Armed if the run's timer has a deadline, or the resolver can read one by its kind.
        RigStores.store(for: land).noteInitDeadline(armed: ResolverDeadline.currentInit != nil || ResolverDeadline.current(for: .onInitialize) != nil)
        if fails { throw DetFetchFailed() }
        return DetFetchOutput(value: 7)
    }
}

/// A tick land whose OnInitialize writes what its resolver returned.
func rigInitLand(fails: Bool) -> LandDefinition<RigState> {
    Land("harness-init", using: RigState.self) {
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
            OnInitialize().prepare { _, ctx in RigInitProbe(land: ctx.landID, fails: fails) } apply: { state, output, _ in
                state.loaded.append("init=\(output?.value ?? -1)")
            }
        }
    }
}

func rigLand(tick: Bool) -> LandDefinition<RigState> {
    Land("harness-rig", using: RigState.self) {
        Rules {
            CanJoin(resolvers: RigAdmitResolver.self) { _, session, _, _ in
                .allow
            }
            HandleAction(RigPing.self).prepare { _, action, _ in RigDeadlineProbe(land: action.land) } apply: { _, _, _, _ in
                DetAck(count: 0, at: 0)
            }
            OnJoin(resolvers: RigLoadResolver.self) { state, loaded, ctx in
                state.loaded.append("\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)=\(loaded?.value ?? "missing")")
            }
            OnLeave(resolvers: RigSaveResolver.self) { _, _, _ in }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

/// A test's own bound on a wait that a regression would leave hanging.
private let rigGiveUp: @Sendable () async -> Void = { try? await safeTaskSleep(for: testHangBound) }

@Suite("KeeperTestHarness: settle, check, step (#1136)", .timeLimit(.minutes(5)))
struct KeeperTestHarnessTests {
    /// A rig land with p1 joined as the client "a" and its OnJoin applied.
    private func rig(tick: Bool, hangBound: Duration = testHangBound) async throws -> (land: KeeperTestHarness<RigState>, store: RigStore, landID: String) {
        let landID = "harness-rig:\(tick ? "tick" : "tickless"):\(UUID().uuidString)"
        let land = try await KeeperTestHarness(rigLand(tick: tick), initialState: RigState(), landID: landID, hangBound: hangBound)
        try await land.join("p1", client: "a")
        try await land.advance(until: "p1's load as a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
        return (land, RigStores.store(for: landID), landID)
    }

    // MARK: The reply fixed in the keeper's step (#1154 P8)

    /// A settle can answer between the keeper's reply and the call's own end (P8). The reply is
    /// read from the join's mark, set in the keeper's segment that fixed it, so `reply(of:)`
    /// steps no tick past the join's own: here the call's task is held after the keeper answered
    /// it, and is let go only once `reply(of:)` stopped advancing. With no mark the reply would
    /// read the call as unanswered and step a second tick, past its bound of one.
    @Test("a reply fixed in the keeper's step steps no further tick while the call's task hasn't ended")
    func replyFixedInTheKeepersStep() async throws {
        let (land, _, _) = try await rig(tick: true)
        let keeper = land.keeper
        let afterReply = HarnessGate()
        land.onReplyFixed { afterReply.open() }
        let call = land.begin(joinAs: "p2", client: "c") { client in
            let decision = try await keeper.join(
                session: PlayerSession(playerID: "p2", isVerified: true), clientID: ClientID(client),
                sessionID: SessionID(client), services: LandServices())
            // The keeper answered; the call's task ends only once the reply stopped advancing.
            await afterReply.wait()
            return decision
        }
        let before = land.ticksStepped
        #expect(try await land.reply(of: call, within: .ticks(1)) == .allow)
        #expect(land.ticksStepped - before == 1, "the reply stepped past the join's own tick")
        try await land.finish()
    }

    /// The same, with the call's task held through the reply's await: once the keeper fixed the
    /// reply, `reply(of:)` reads the call's value, bounded by the harness's hang bound, and a
    /// call that never ends fails named instead of parking the test (#614; Codex on #1361).
    @Test("a reply fixed in the keeper's step whose call never ends fails named within the hang bound")
    func replyFixedButCallNeverEndsFailsNamed() async throws {
        let (land, _, _) = try await rig(tick: true, hangBound: .seconds(1))
        let keeper = land.keeper
        let afterReply = HarnessGate()
        defer { afterReply.open() }
        let call = land.begin(joinAs: "p2", client: "c") { client in
            let decision = try await keeper.join( // keeper-entry: allow the call under the harness is a raw join whose task the test holds, as the row above
                session: PlayerSession(playerID: "p2", isVerified: true), clientID: ClientID(client),
                sessionID: SessionID(client), services: LandServices())
            // Kept closed through the reply's await.
            await afterReply.wait()
            return decision
        }
        let outcome = await raceDeadline(testHangBound) { try await land.reply(of: call, within: .ticks(1)) }
        guard case .finished(.failure(let error)) = outcome else {
            Issue.record("the reply didn't fail within the hang bound: \(outcome)"); return
        }
        #expect(error is HarnessFailure, "\(error)")
    }

    // MARK: What P5 showed

    @Test("a run parked on a harness hold is at rest: the land settles, the state is read, no tick is stepped", arguments: [false, true])
    func heldRunIsAtRest(tick: Bool) async throws {
        let (land, store, _) = try await rig(tick: tick)
        let before = land.ticksStepped
        land.hold(.onLeave)
        // The rejoin kicks the session "a", whose leave's save parks on the hold.
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(try await land.state.loaded == ["p1:a=none"])
        #expect(land.ticksStepped == before)
        #expect(!rejoin.isEnded)
        #expect(store.reads == ["p1:a=none"], "the rejoin read the store before the old session saved")
        #expect(await land.port.standing().parkedWorkers == 1)
        await land.release(.onLeave)
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        try await land.advance(until: "p1's load as b", within: .ticks(2)) { $0.loaded.count == 2 }
        #expect(try await land.state.loaded == ["p1:a=none", "p1:b=saved-by-a"])
        #expect(await land.port.standing().parkedWorkers == 0)
        try await land.leave("p1", client: "b")
        try await land.finish()
    }

    /// P5's control, with its witness: the settle wait is parked in the keeper before the land
    /// is read, and still parked after segments that would have answered it.
    @Test("an unheld running resolver keeps the land unsettled", arguments: [false, true])
    func unheldRunKeepsTheLandUnsettled(tick: Bool) async throws {
        let (land, store, _) = try await rig(tick: tick)
        let closed = TestGate()
        store.gate = closed
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        // The save runs, unheld, and waits on the test's own gate.
        #expect(await closed.waitForArrivals(1))
        let parked = HarnessGate()
        await land.port.onSettleWaitParked { parked.open() }
        let settle = Task { await land.settle() }
        #expect(await parked.wait(giveUp: rigGiveUp), "the settle wait never registered in the core")
        // Each of these is a segment of the keeper's core, whose end re-checks the wait.
        for _ in 0 ..< 5 { _ = await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) }
        let during = await land.port.standing()
        #expect(during.settleWaiters == 1, "the settle was answered while the save ran")
        // The save is the takeover's OnLeave resolver: a flow request on the leave flow (the
        // default since #1335 F4b), a core effect on the leave drive (`KEEPER_LEAVE_PATH=drive`).
        let onFlow = KeeperLeavePath.forNewKeepers != .drive
        #expect(during.effectsInFlight == (onFlow ? 0 : 1) && during.flowRequestsInFlight == (onFlow ? 1 : 0), "\(during)")
        #expect(during.parkedWorkers == 0)
        closed.open()
        #expect(await settle.value == .settled)
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        try await land.finish()
    }

    // MARK: The hold's protocol

    /// A release lands between a run's enrolment on the hold and its note to the keeper. The
    /// release must account for that run, or the keeper's count of held runs stays one too high.
    @Test("a release between a run's enrolment and its note leaves no run counted as held", arguments: [false, true])
    func releaseBetweenEnrolmentAndNote(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        let atSeam = HarnessGate()
        let go = HarnessGate()
        land.onBeforeParkNote { _ in
            atSeam.open()
            await go.wait(giveUp: rigGiveUp)
        }
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await atSeam.wait(giveUp: rigGiveUp), "the save never reached the hold")
        await land.release(.onLeave)
        go.open()
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().parkedWorkers == 0)
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        try await land.advance(until: "p1's load as b", within: .ticks(2)) { $0.loaded == ["p1:a=none", "p1:b=saved-by-a"] }
        try await land.finish()
    }

    @Test("two runs of one kind park on one hold, and one release lets both go", arguments: [false, true])
    func twoRunsOfOneKind(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        try await land.join("p2", client: "c")
        land.hold(.onLeave)
        let first = land.begin(join: "p1", client: "b", verified: true)
        let second = land.begin(join: "p2", client: "d", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().parkedWorkers == 2)
        #expect(!first.isEnded && !second.isEnded)
        await land.release(.onLeave)
        _ = try await land.reply(of: first, within: .ticks(4))
        _ = try await land.reply(of: second, within: .ticks(4))
        #expect(await land.port.standing().parkedWorkers == 0)
        try await land.finish()
    }

    @Test("held, released and held again: the second hold counts its own run only", arguments: [false, true])
    func heldReleasedHeldAgain(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        land.hold(.onLeave)
        let first = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        await land.release(.onLeave)
        // A second release of the same hold does nothing.
        await land.release(.onLeave)
        _ = try await land.reply(of: first, within: .ticks(4))
        land.hold(.onLeave)
        let second = land.begin(join: "p1", client: "e", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().parkedWorkers == 1)
        #expect(!second.isEnded)
        await land.release(.onLeave)
        _ = try await land.reply(of: second, within: .ticks(4))
        #expect(await land.port.standing().parkedWorkers == 0)
        try await land.finish()
    }

    /// On the join flow (#954 5c) CanJoin's and OnJoin's resolvers run once, merged, and a
    /// harness holds that run as CanJoin's (the group's deadline kind, F-d): OnJoin's resolver
    /// is inside the held run, and the insert follows it.
    @Test("a join's merged resolver run parks on the CanJoin hold; released, CanJoin's and OnJoin's resolvers run and the join is inserted", arguments: [false, true])
    func canJoinHoldParksTheMergedRun(tick: Bool) async throws {
        let (land, store, _) = try await rig(tick: tick)
        land.hold(.canJoin)
        let first = land.begin(join: "p2", client: "c", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().parkedWorkers == 1)
        #expect(await land.keeper.playerCount() == 1, "p2 was inserted before its resolvers ran")
        #expect(!first.isEnded)
        #expect(store.reads == ["p1:a=none"], "OnJoin's resolver ran outside the held run")
        await land.release(.canJoin)
        _ = try await land.reply(of: first, within: .ticks(4))
        try await land.advance(until: "p2's load", within: .ticks(2)) { $0.loaded.count == 2 }
        #expect(await land.keeper.playerCount() == 2)
        #expect(await land.port.standing().parkedWorkers == 0)
        try await land.finish()
    }

    /// A newer login for the same player supersedes the older join at its intake while the
    /// older's merged run was launched but hasn't taken its parked inputs (#954 5c, F1). The
    /// harness hold widens the window; in production it is the run's task start. The older's
    /// run finds its instance ended and runs no resolver; the newer join commits.
    @Test("a login superseded before its launched run takes its inputs ends without its resolvers; the newer login commits", arguments: [false, true])
    func supersededBeforeTheRunTakesItsInputs(tick: Bool) async throws {
        let (land, store, _) = try await rig(tick: tick)
        land.hold(.canJoin)
        let older = land.begin(join: "p2", client: "c", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().parkedWorkers == 1)
        let newer = land.begin(join: "p2", client: "d", verified: true)
        #expect(await land.settle() == .settled)
        await land.release(.canJoin)
        await #expect(throws: (any Error).self, "the older login was superseded") {
            _ = try await land.reply(of: older, within: .ticks(4))
        }
        _ = try await land.reply(of: newer, within: .ticks(4))
        try await land.advance(until: "p2's load", within: .ticks(2)) { $0.loaded.count == 2 }
        #expect(await land.keeper.playerCount() == 2)
        #expect(store.reads.filter { $0.hasPrefix("p2:") }.count == 1, "the superseded login's resolvers ran: \(store.reads)")
        // Both logins ended, and the row kept for the older run's take went with it.
        #expect(older.isEnded && newer.isEnded)
        #expect(await land.port.standing().parkedWorkers == 0)
        #expect(land.keeper.liveTurns?.keeperBehavior.flowReads?.joinRowCount == 0, "a kept row outlived its run's take")
        try await land.finish()
    }

    /// #954 5c (Review on MF2(c)): on the join flow a cancel during the takeover gate's wait
    /// answers the join at once, while the kick's leave goes on. A new login for the same player
    /// then must wait for that leave: its intake sees the leave in flight, and its OnJoin runs
    /// after the old OnLeave, reading what that OnLeave saved. The save is held on the store's
    /// gate (a real await in the resolver), never by timing.
    @Test("a cancelled takeover's leave goes on; a new login waits for it and its OnJoin follows the old OnLeave", arguments: [false, true])
    func rejoinAfterACancelledTakeoverFollowsTheOldLeave(tick: Bool) async throws {
        let (land, store, _) = try await rig(tick: tick)
        let save = TestGate()
        store.gate = save
        defer { save.open() }
        let keeper = land.keeper
        // The takeover: "b" kicks "a", whose OnLeave save waits on the store's gate.
        let takeover = Task {
            try await keeper.join(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices())
        }
        #expect(await save.waitForArrivals(1), "the kick's save never started")
        takeover.cancel()
        let cancelled = await raceDeadline(testHangBound) { try await takeover.value }
        guard case .finished(.failure) = cancelled else {
            Issue.record("the cancelled takeover wasn't answered with an error while the kick's save waited: \(cancelled)")
            return
        }
        // At once, a new login for the same player, while the old OnLeave's save still waits.
        // Through the keeper, as the takeover: the harness answers only the joins it began.
        let rejoin = Task {
            try await keeper.join(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c"), sessionID: SessionID("c"), services: LandServices())
        }
        guard case .finished = await raceDeadline(testHangBound, { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }) else {
            Issue.record("the new login didn't wait for the old leave")
            return
        }
        #expect(!store.reads.contains { $0.hasPrefix("p1:c=") }, "the new login's OnJoin resolver ran before the old OnLeave: \(store.reads)")
        #expect(!keeper.isDraining, "the room was destroyed with a leave in flight")

        save.open()
        // The old OnLeave applies (on a tick land at a tick), then the new login commits.
        _ = try await joinSteppingTicks(keeper) { try await rejoin.value }
        #expect(await land.port.settle(within: testHangBound) == .settled)
        #expect(await keeper.currentState().loaded == ["p1:a=none", "p1:c=saved-by-a"], "OnJoin(new) after OnLeave(old)")
        #expect(!keeper.isDraining)
    }

    @Test("a dropped harness lets its parked runs go")
    func droppedHarnessLetsRunsGo() async throws {
        // Tickless: once the run is let go, the kicking join needs no tick for the kick's leave to
        // apply (#1097 step 6), and nothing steps one after the harness is gone.
        var land: KeeperTestHarness<RigState>? = try await rig(tick: false).land
        land?.hold(.onLeave)
        let rejoin = try #require(land).begin(join: "p1", client: "b", verified: true)
        #expect(await land?.settle() == .settled)
        #expect(!rejoin.isEnded)
        // The call's task holds the keeper, not the harness; the parked run holds neither. The
        // harness is gone at once, before any bounded wait: nothing else holds it.
        weak let dropped = land
        land = nil
        let stillAlive = dropped != nil
        try #require(!stillAlive, "something still holds the dropped harness (the hold seam?)")
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp), "the parked run was never let go")
    }

    /// The same on a tick land. Letting the run go doesn't end the keeper, and the harness steps
    /// nothing once it is gone: the kicking join then waits for the tick that applies the kick's
    /// leave (#1097 step 6), which is the test's to step, as any tick is. With the run still
    /// parked no tick would end the join.
    @Test("a dropped harness on a tick land lets its parked runs go: the join behind the leave ends once the test steps the leave's tick")
    func droppedHarnessLetsRunsGoOnATickLand() async throws {
        var land: KeeperTestHarness<RigState>? = try await rig(tick: true).land
        let keeper = try #require(land).keeper
        land?.hold(.onLeave)
        let rejoin = try #require(land).begin(join: "p1", client: "b", verified: true)
        #expect(await land?.settle() == .settled)
        #expect(!rejoin.isEnded)
        weak let dropped = land
        land = nil
        let stillAlive = dropped != nil
        try #require(!stillAlive, "something still holds the dropped harness (the hold seam?)")
        #expect(!rejoin.isEnded, "the join ended with no tick stepped for the kick's leave")
        // The dropped harness's parks were released in the core, for good (#1154 D2: its owner's
        // release is sticky), so nothing is left for the test to undo: with the run still parked
        // the join would never end, and the stepper would throw.
        let (ended, ticks) = try await ticksStepped(on: keeper) {
            try await joinSteppingTicks(keeper) { await rejoin.ended.wait(giveUp: rigGiveUp) }
        }
        #expect(ticks >= 1, "the join was answered without the leave's tick")
        #expect(ended, "the parked run was never let go")
        await keeper.forceShutdown()
    }

    /// A join the keeper answered, but whose call doesn't return (here the test's own closure
    /// parks after the keeper's answer), fails the stepper named within its answer bound, instead
    /// of parking the test past its time limit (#614; mini-1's serial hang at ActionJobTests).
    @Test("joinSteppingTicksOnTickLand: a join that doesn't return after the keeper answered it throws, named, within the answer bound")
    func joinSteppingTicksBoundsTheAnswer() async throws {
        let (land, _, _) = try await rig(tick: true)
        let keeper = land.keeper
        let parked = TestGate()
        defer { parked.open() }
        let outcome = await raceDeadline(testHangBound) {
            try await joinSteppingTicksOnTickLand(keeper, answerBound: .seconds(1)) {
                _ = try await keeper.join( // keeper-entry: allow the stepper under test drives a raw join
                    session: PlayerSession(playerID: "p2", isVerified: true), clientID: ClientID("p2"), sessionID: SessionID("p2"), services: LandServices()
                )
                await parked.arrive()
            }
        }
        guard case .finished(.failure(let error)) = outcome else {
            Issue.record("the stepper didn't throw within the hang bound: \(outcome)"); return
        }
        #expect(error is ManualTickError, "\(error)")
        #expect(await keeper.currentState().loaded.contains { $0.hasPrefix("p2:") }, "the join wasn't answered before the bound")
        await keeper.forceShutdown()
    }

    /// The tickless branch: a join held in its CanJoin resolver is never answered; the stepper
    /// throws, named, within its answer bound instead of parking the test (#614).
    @Test("joinSteppingTicksOnTickLand: a tickless join that isn't answered throws, named, within the answer bound")
    func joinSteppingTicksBoundsATicklessJoin() async throws {
        let (land, _, _) = try await rig(tick: false)
        let keeper = land.keeper
        land.hold(.canJoin)
        let outcome = await raceDeadline(testHangBound) {
            try await joinSteppingTicksOnTickLand(keeper, answerBound: .seconds(1)) {
                try await keeper.join( // keeper-entry: allow the stepper under test drives a raw join
                    session: PlayerSession(playerID: "p2", isVerified: true), clientID: ClientID("p2"), sessionID: SessionID("p2"), services: LandServices()
                )
            }
        }
        await land.release(.canJoin)
        guard case .finished(.failure(let error)) = outcome else {
            Issue.record("the stepper didn't throw within the hang bound: \(outcome)"); return
        }
        #expect(error is ManualTickError, "\(error)")
        await keeper.forceShutdown()
    }

    /// A join still waiting for the leave's tick when the land is shut down is answered by the
    /// shutdown, with no tick: nothing is left parked.
    @Test("a dropped harness on a tick land, then a shutdown: the join behind the leave is answered without a tick")
    func droppedHarnessThenShutdownAnswersTheWaitingJoin() async throws {
        var land: KeeperTestHarness<RigState>? = try await rig(tick: true).land
        let keeper = try #require(land).keeper
        land?.hold(.onLeave)
        let rejoin = try #require(land).begin(join: "p1", client: "b", verified: true)
        #expect(await land?.settle() == .settled)
        land = nil
        await keeper.forceShutdown()
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp), "the shutdown left the join parked")
    }

    @Test("a hold left armed fails finish by name, and its runs are let go")
    func finishNamesAnOpenHold() async throws {
        // Tickless, for the same reason as `droppedHarnessLetsRunsGo`.
        let (land, _, _) = try await rig(tick: false)
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        do {
            try await land.finish()
            Issue.record("finish passed with a hold armed")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("onLeave"))
        }
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp), "the parked run was not let go")
    }

    // MARK: The sub-models (#1382)

    @Test("every core step reports the model's sub-models: the found set is membership's", arguments: [false, true])
    func subModelsFound(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        // A sub-model nested in another struct, held as an optional or missing its conformance
        // drops out of this set.
        #expect(land.subModelsFound == ["membership", "syncCounters", "tickCounters"])
        try land.checkSubModels("after the rig's join")
        try await land.leave("p1", client: "a")
        try await land.finish()
    }

    /// Review on #1394: a break a core step reports fails the driving call at its settle, not
    /// only an explicit `checkSubModels`. The break rides a real step's report: the join's own
    /// steps carry it, and the join's settle throws.
    @Test("a broken invariant a step reports fails the driving call's settle", arguments: [false, true])
    func brokenInvariantFailsTheSettle(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        land.injectSubModelViolation("membership: I1: injected by the test")
        let routes = land.subModelRoutes.count
        let join = land.begin(join: "p2", client: "c")
        do {
            _ = try await land.reply(of: join)
            Issue.record("the join's settle passed with a broken invariant reported")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("a sub-model invariant broke"), "\(failure)")
            #expect(failure.description.contains("injected by the test"), "\(failure)")
        }
        #expect(land.subModelRoutes.count > routes, "no core step reported during the join")
        // The check cleared what it threw: the join's reply now comes as usual.
        _ = try await land.reply(of: join)
        try await land.finish()
    }

    /// The same through `settled` (a leave, a send, a tick, a state read): the leave's steps
    /// carry the break, and the settle after the leave throws.
    @Test("a broken invariant a step reports fails the settle after a leave", arguments: [false, true])
    func brokenInvariantFailsTheSettleAfterALeave(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        land.injectSubModelViolation("membership: I1: injected by the test")
        let routes = land.subModelRoutes.count
        do {
            try await land.leave("p1", client: "a")
            Issue.record("the leave's settle passed with a broken invariant reported")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("after leave(p1 as a): a sub-model invariant broke"), "\(failure)")
            #expect(failure.description.contains("injected by the test"), "\(failure)")
        }
        #expect(land.subModelRoutes.count > routes, "no core step reported during the leave")
        try await land.finish()
    }

    /// P3's I1 break (18 lines over the full suite, all after a teardown): the teardown's clear
    /// ended every reservation and left the place of a rejoin waiting behind the old session's
    /// leave, which then named a place no longer reserved.
    @Test("a shutdown while a rejoin holds its place leaves every sub-model invariant intact (I1)", arguments: [false, true])
    func shutdownWithAPlaceHeld(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        land.hold(.onLeave)
        // The rejoin of p1 waits behind the old session's leave, holding p1's place.
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        await land.keeper.forceShutdown()
        await land.release(.onLeave)
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp), "the shutdown left the rejoin parked")
        _ = try? await land.reply(of: rejoin, within: .ticks(1))
        #expect(land.subModelsFound == ["membership", "syncCounters", "tickCounters"])
        #expect(throws: Never.self) { try land.checkSubModels("after the shutdown") }
        try await land.finish()
    }

    /// Review on #1394: the hook must run at the end of the step that ends a join flow's
    /// instance, whatever entry that step came through. On a live keeper today that is an input
    /// step (`flowStep`, here the drain's walk after the shutdown): the join's resolve link takes
    /// no request deadline and its worker always returns a `.flowStep` input (no `.noResult`),
    /// its takeover wait has no deadline and its call ignores cancellation (a cancel comes in as
    /// `.joinCallerCancelled`), and the land's end walks the flows from an input step, so no join
    /// instance ends through `handleAbandoned` or `handleWaitEnded`. The lint's `entry` rule
    /// keeps those two entries reporting when one does.
    @Test("the step that ends a rejoin's attempt at a shutdown reports its sub-models", arguments: [false, true])
    func attemptEndStepReports(tick: Bool) async throws {
        let (land, _, _) = try await rig(tick: tick)
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        let before = land.subModelRoutes.count
        await land.keeper.forceShutdown()
        await land.release(.onLeave)
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp), "the shutdown left the rejoin parked")
        _ = try? await land.reply(of: rejoin, within: .ticks(1))
        let after = Array(land.subModelRoutes.dropFirst(before))
        // The shutdown, the drain's start, then the flow step whose walk ends the attempt.
        #expect(after.contains("shutdown"), "\(after)")
        #expect(after.contains("flowStep"), "the step that ended the attempt didn't report: \(after)")
        #expect(throws: Never.self) { try land.checkSubModels("after the shutdown") }
        try await land.finish()
    }

    // MARK: The outcomes

    @Test("a join begun on an ended land throws the join's own refusal")
    func refusedJoinArrives() async throws {
        let (land, _, _) = try await rig(tick: true)
        await land.keeper.forceShutdown()
        do {
            try await land.join("p2", client: "c")
            Issue.record("the join was answered on an ended land")
        } catch let refusal as JoinError {
            guard case .landShuttingDown = refusal else {
                Issue.record("refused with \(refusal)")
                return
            }
        }
    }

    @Test("an ended land is told apart from a settled one")
    func endedOutcome() async throws {
        let (land, _, _) = try await rig(tick: true)
        await land.keeper.forceShutdown()
        #expect(await land.settle() == .ended)
        let before = land.ticksStepped
        do {
            try await land.advance(ticks: 1)
            Issue.record("a tick was stepped on an ended land")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("the land ended"))
        }
        #expect(land.ticksStepped == before)
    }

    @Test("a land that never settles fails by its hang bound, naming what is in flight")
    func hungOutcome() async throws {
        let (land, store, _) = try await rig(tick: true)
        let closed = TestGate()
        store.gate = closed
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await closed.waitForArrivals(1))
        // Shortened only now: the setup above ran under the full bound.
        let fullBound = land.hangBound
        land.setHangBound(.milliseconds(200))
        let before = land.ticksStepped
        do {
            try await land.advance(ticks: 1)
            Issue.record("a tick was stepped with a save in flight")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("not settled after"))
            // The save: a flow request on the leave flow (the default, F4b), an effect on the drive.
            let inFlight = KeeperLeavePath.forNewKeepers == .drive ? "1 effect(s) and 0 flow request(s)" : "0 effect(s) and 1 flow request(s)"
            #expect(failure.description.contains("\(inFlight) in flight, 0 parked"), "\(failure)")
            #expect(failure.description.contains("join(p1 as b)"))
        }
        #expect(land.ticksStepped == before)
        closed.open()
        // The rejoin is answered after the tick that applies the kick's leave (#1097 step 6).
        land.setHangBound(fullBound)
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp))
    }

    /// The step that fails a land hands its teardown to an owner task, which starts the drain
    /// later. Between the two nothing is in flight, and the land must not read as settled.
    @Test("a land whose teardown is requested and not started doesn't settle; it ends")
    func teardownPendingIsNotSettled() async throws {
        let (land, _, _) = try await rig(tick: true)
        let teardown = TestGate()
        defer { teardown.open() }
        await land.keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        await land.keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "harness", position: LandFailurePosition(stage: .syncPhase)))
        #expect(await teardown.waitForArrivals(1), "the teardown never reached its hold")
        let parked = HarnessGate(), first = HarnessGate()
        await land.port.onSettleWaitParked { parked.open(); first.open() }
        let before = land.ticksStepped
        let settle = Task { await land.settle() }
        // Whichever comes first, the settle's park or its answer: an answer with the teardown
        // pending fails here at once, not at the bound.
        let answered = Task { _ = await settle.value; first.open() }
        defer { answered.cancel() }
        #expect(await first.wait(giveUp: rigGiveUp))
        try #require(parked.isOpen, "the settle answered with the teardown pending")
        teardown.open()
        #expect(await settle.value == .ended)
        #expect(land.ticksStepped == before)
    }

    @Test("a frozen land is refused by name: it steps no tick until a resume, and the harness has none")
    func frozenLandIsRefused() async throws {
        let (land, _, _) = try await rig(tick: true)
        #expect(await land.keeper.debugFreeze(generation: 1, timeout: .seconds(3600)))
        guard case let .unsupported(why) = await land.settle() else {
            Issue.record("a frozen land answered a settle as something else")
            return
        }
        #expect(why.contains("frozen"))
        do {
            try await land.advance(ticks: 1)
            Issue.record("a tick was stepped on a frozen land")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("frozen"))
        }
    }

    /// On the join flow (#954 5c) a join on a tick land commits at the next tick, so the direct
    /// join stays in flight. With no count of joins (#1154 D3), a join the harness didn't begin
    /// is not the harness's to name: its merged run is work in flight like any other, and once
    /// it waits for its tick the land is at rest. Before #1154 the settle refused it by name, as
    /// "one more arrival than it began".
    @Test("a join made on the keeper directly is waited for as work in flight, not refused")
    func foreignJoinIsRefused() async throws {
        let (land, _, _) = try await rig(tick: true)
        let keeper = land.keeper
        let foreign = keeper.makeJoin(
            session: PlayerSession(playerID: "p9", isVerified: true), clientID: ClientID("z"), sessionID: SessionID("z"),
            services: LandServices(), admitThroughTransport: false)
        await foreign.waitForIntake()
        #expect(await land.settle() == .settled)
        try await land.advance(ticks: 1)
        #expect(try await foreign.outcome().decision == .allow)
        #expect(await keeper.playerCount() == 2)
        try await land.finish()
    }

    // MARK: Initialization

    /// The harness builds its keeper without the eager start, then starts and awaits the
    /// initialization itself: the resolver ran once, under the harness's seams (deadline off),
    /// and the state is the initialized one.
    ///
    /// Run both ways (Review of #1151): with the eager start deferred, nothing but the harness's
    /// `initialize()` starts the land, so removing that await fails; without the binding, a
    /// harness put back on the eager init fails whenever its read comes first.
    @Test("the first read is of an initialized land, with its initialization's deadline off", arguments: [false, true])
    func firstReadIsOfAnInitializedLand(defersInitialization: Bool) async throws {
        let landID = "harness-init:\(UUID().uuidString)"
        let land = try await LandKeeperTesting.$defersInitialization.withValue(defersInitialization) {
            try await KeeperTestHarness(rigInitLand(fails: false), initialState: RigState(), landID: landID, hangBound: testHangBound)
        }
        #expect(try await land.state.loaded == ["init=7"])
        #expect(land.ticksStepped == 0)
        #expect(RigStores.store(for: landID).initDeadlinesArmed == [false])
        try await land.finish()
    }

    /// A test's own overrides, the general init one and the per-kind one, don't reach the
    /// initialization the harness drives: neither its timer nor the resolver's query sees one
    /// (Codex r2 on #1151, item 4).
    @Test("a test's initialization deadline overrides don't reach the harness's initialization")
    func initOverridesAreOff() async throws {
        let landID = "harness-init:\(UUID().uuidString)"
        let land = try await ResolverDeadline.$kindOverridesForTesting.withValue([.onInitialize: .seconds(600)]) {
            try await ResolverDeadline.$initOverrideForTesting.withValue(.seconds(600)) {
                try await KeeperTestHarness(rigInitLand(fails: false), initialState: RigState(), landID: landID, hangBound: testHangBound)
            }
        }
        #expect(RigStores.store(for: landID).initDeadlinesArmed == [false])
        try await land.finish()
    }

    @Test("a land whose initialization fails gives no harness: the failure is named")
    func failedInitializationIsNamed() async throws {
        do {
            _ = try await KeeperTestHarness(rigInitLand(fails: true), initialState: RigState(), landID: "harness-init:\(UUID().uuidString)")
            Issue.record("a harness was returned for a land that failed its initialization")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("failed its initialization"))
            #expect(failure.description.contains("harness-init"))
        }
    }

    /// The land is shut down while a begun join's old-session save is parked on a hold. The
    /// reply never steps a tick for it. On the join flow (#954 5c, F-b) the land's end answers
    /// the join `landShuttingDown` while the run is still parked, so the reply returns that
    /// answer instead of waiting on the call's end.
    @Test("a reply awaited while the land ends with the call's run parked gets the land's answer, with no tick stepped")
    func replyWhenTheLandEndsUnderAHold() async throws {
        let (land, _, _) = try await rig(tick: true)
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        let before = land.ticksStepped
        let keeper = land.keeper
        let stop = Task { await keeper.forceShutdown() }
        // The shutdown's drain has started before the reply is awaited, so no settle of the
        // reply's can precede it.
        await keeper.waitUntilDrainStartedForTesting()
        // Whichever comes first, the reply's answer or its wait on the call's own end: a reply
        // that waits (the parked-run refusal missing) fails here at once, not at the bound.
        let first = HarnessGate()
        land.onReplyWaitsOnEnd { first.open() }
        let reply = Task { () -> Result<JoinDecision, any Error> in
            defer { first.open() }
            do { return .success(try await land.reply(of: rejoin, within: .ticks(4))) } catch { return .failure(error) }
        }
        #expect(await first.wait(giveUp: rigGiveUp))
        try #require(land.repliesWaitingOnEnd == 0, "the reply waited on the call's end instead of naming the hold")
        switch await reply.value {
        case .success:
            Issue.record("the join was answered on a land shut down under its hold")
        case .failure(let refusal as JoinError):
            guard case .landShuttingDown = refusal else { Issue.record("the reply threw \(refusal)"); break }
        case .failure(let other):
            Issue.record("the reply threw \(other)")
        }
        #expect(land.ticksStepped == before)
        await land.release(.onLeave)
        let stopped = HarnessGate()
        Task {
            await stop.value
            stopped.open()
        }
        #expect(await stopped.wait(giveUp: rigGiveUp), "the shutdown never finished after the release")
    }

    /// A call that already ended keeps its own answer when the land ends with another call's run
    /// parked on a hold (Codex r2, item 1).
    @Test("a reply already available is returned when the land ends with another call's run parked")
    func endedCallKeepsItsReplyUnderAnotherHold() async throws {
        let landID = "harness-rig:tick:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(rigLand(tick: true), initialState: RigState(), landID: landID, hangBound: testHangBound)
        let completed = land.begin(join: "p1", client: "a")
        _ = try await land.reply(of: completed)
        try await land.advance(until: "p1's load as a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
        try #require(completed.isEnded)
        land.hold(.onLeave)
        // Verified: an unverified rejoin of a joined player is refused at intake (#1097 step 6),
        // and then nothing would park.
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.port.standing().parkedWorkers == 1, "the rejoin's kick didn't park on the OnLeave hold")
        await land.keeper.forceShutdown()
        #expect(await land.settle() == .ended)
        let result: Result<JoinDecision, any Error>
        do { result = .success(try await land.reply(of: completed, within: .ticks(0))) } catch { result = .failure(error) }
        await land.release(.onLeave)
        guard case .success(.allow) = result else {
            Issue.record("a hold on another call masked the already available reply: \(result)")
            return
        }
        #expect(await rejoin.ended.wait(giveUp: rigGiveUp))
    }

    // MARK: The requests

    @Test("leave with the OnLeave hold armed is refused by name instead of waiting on the hold")
    func leaveUnderItsHoldIsRefused() async throws {
        let (land, _, _) = try await rig(tick: true)
        land.hold(.onLeave)
        do {
            try await land.leave("p1", client: "a")
            Issue.record("leave returned with its hold armed")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("OnLeave hold is armed"))
        }
        await land.release(.onLeave)
        try await land.leave("p1", client: "a")
        try await land.finish()
    }

    /// `send` goes through `submitAction`, which answers at intake. The keeper's other entry
    /// waits for the job's result, which needs a tick the harness hasn't stepped.
    @Test("send on a tick land returns at intake, and the action applies at the next tick")
    func sendOnATickLand() async throws {
        let applied = DetAppliedTicks()
        var services = LandServices()
        services.register(applied, as: DetAppliedTicks.self)
        let land = try await KeeperTestHarness(
            detResolverLand(), initialState: DetState(), services: services,
            landID: "harness-send:\(UUID().uuidString)", hangBound: testHangBound)
        try await land.join("p1", client: "a")
        let sent = Task { try await land.send(DetFetched(tag: "f"), from: "p1", client: "a") }
        let returned = HarnessGate()
        Task {
            _ = await sent.result
            returned.open()
        }
        guard await returned.wait(giveUp: rigGiveUp) else {
            Issue.record("send did not return at intake")
            return
        }
        guard case let .pending(sequence) = try await sent.value else {
            Issue.record("an action with a resolver was answered at intake")
            return
        }
        #expect(applied.all.isEmpty, "the action applied before a tick")
        try await land.advance(ticks: 1)
        #expect(applied.all.count == 1)
        // On a tick land the job's outcome is the ACK; the handler's response goes to the sink.
        guard case .none = try await land.jobAnswer(of: sequence) else {
            Issue.record("the job's outcome on a tick land is not the ACK")
            return
        }
        try await land.finish()
    }

    // MARK: Timers

    @Test("a test's per-kind deadline override doesn't reach a run the harness drives")
    func perKindOverridesAreOffToo() async throws {
        try await ResolverDeadline.$kindOverridesForTesting.withValue([.onLeave: .seconds(600), .action: .seconds(600)]) {
            let (land, store, landID) = try await rig(tick: true)
            try await land.join("p1", client: "b", verified: true)
            #expect(store.deadlinesArmed == [false])
            _ = try await land.send(RigPing(land: landID), from: "p1", client: "b")
            #expect(store.actionDeadlinesArmed == [false])
            try await land.finish()
        }
    }

    @Test("a harness-built land runs its join, leave and action resolvers with no deadline, whichever task began the call", arguments: [false, true])
    func resolverDeadlinesAreOff(tick: Bool) async throws {
        // The suite binds no deadline override: the setting is the keeper's own.
        #expect(ResolverDeadline.current != nil)
        let (land, store, landID) = try await rig(tick: tick)
        try await land.join("p1", client: "b", verified: true)
        #expect(store.deadlinesArmed == [false])
        _ = try await land.send(RigPing(land: landID), from: "p1", client: "b")
        #expect(store.actionDeadlinesArmed == [false])
        try await land.finish()
    }

    // MARK: Build options (#1319 H1)

    /// `recording: true` builds a recording keeper: the harness-driven join is in its record,
    /// on the tick that applied it. Without it there is no recorder (the control: a harness
    /// that ignored the option would pass the first row by accident only if it always recorded).
    @Test("a harness built with recording on keeps a record of what it drove; off, none", arguments: [false, true])
    func recordingOption(recording: Bool) async throws {
        let landID = "harness-rig:record:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(rigLand(tick: true), initialState: RigState(), landID: landID, recording: recording, hangBound: testHangBound)
        try await land.join("p1", client: "a")
        try await land.advance(until: "p1's load as a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
        let recorder = await land.keeper.getReevaluationRecorder()
        if recording {
            let frames = try await #require(recorder).getAllFrames()
            let joins = frames.flatMap(\.lifecycleEvents).filter { $0.kind == "join" }
            #expect(joins.map(\.playerID) == ["p1"], "the harness's join is recorded once: \(joins.map(\.playerID))")
        } else {
            #expect(recorder == nil, "a harness built without recording has a recorder")
        }
        try await land.finish()
    }

    /// `transport:` attaches the test's transport before the initialization: a tick land's sync
    /// phase runs on it, and the land's end tells it. The land still settles with it attached (a
    /// transport whose work the settle didn't see would hang the join's reply). The harness's join
    /// is the keeper's own, not an adapter's: no in-step admission is asked of the transport
    /// (mini-1 at 629de7b3, both join paths), so the row doesn't read one.
    @Test("a harness built with a transport settles with it attached, runs a tick land's sync phase on it and tells it the land's end", arguments: [false, true])
    func transportOption(tick: Bool) async throws {
        let transport = HarnessCountingTransport()
        let landID = "harness-rig:transport:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(rigLand(tick: tick), initialState: RigState(), landID: landID, transport: transport, hangBound: testHangBound)
        try await land.join("p1", client: "a")
        try await land.advance(until: "p1's load as a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
        if tick { #expect(transport.syncPhases > 0, "no sync phase ran on the test's transport") }
        try await land.finish()
        await land.keeper.forceShutdown()
        #expect(transport.destroyed == 1, "the land's end wasn't told to the test's transport")
    }

    @Test("a definition with an empty-room timer is refused by name")
    func emptyRoomTimerIsRefused() async throws {
        let definition = Land("harness-timer", using: RigState.self) {
            Lifetime {
                DestroyWhenEmpty(after: .seconds(1))
            }
        }
        do {
            _ = try await KeeperTestHarness(definition, initialState: RigState())
            Issue.record("a definition with DestroyWhenEmpty was accepted")
        } catch let failure as HarnessFailure {
            #expect(failure.description.contains("DestroyWhenEmpty"))
            #expect(failure.description.contains("harness-timer"))
        }
    }
}

/// A transport that counts the sync phases and the land's end the keeper tells it of.
private final class HarnessCountingTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var phases = 0
    private var destroys = 0
    var syncPhases: Int { lock.withLock { phases } }
    var destroyed: Int { lock.withLock { destroys } }

    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        InStepJoinAdmission(.notAdmitted)
    }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async { lock.withLock { destroys += 1 } }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        lock.withLock { phases += 1 }
        return InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

// MARK: Replay (#1319 §3.3)

@Suite("KeeperReplay: a record replayed through every tick it holds (#1319)", .timeLimit(.minutes(5)))
struct KeeperReplayTests {
    /// A live tick land run under the harness with recording on: p1 joins, two more ticks.
    private func recordLive() async throws -> (record: any ReevaluationSource, state: RigState, ticks: Int) {
        let landID = "harness-rig:replay:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(rigLand(tick: true), initialState: RigState(), landID: landID, recording: true, hangBound: testHangBound)
        try await land.join("p1", client: "a")
        try await land.advance(ticks: 2)
        let keeper = land.keeper
        let recorder = try #require(await keeper.getReevaluationRecorder())
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: landID, landType: "harness-rig", createdAt: Date(timeIntervalSince1970: 1_800_000_000), metadata: [:],
            landDefinitionID: "harness-rig", rngSeed: await keeper.getRngSeed()))
        await keeper.waitForRecorderSubmissionsForTesting()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("keeper-replay-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await recorder.save(to: path)
        let state = await keeper.currentState()
        let ticks = land.ticksStepped
        try await land.finish()
        return (try ReevaluationRecordFile.openSource(filePath: path), state, ticks)
    }

    @Test("replay(record:) steps every tick the record holds, and the replayed state is the live one")
    func replayStepsTheRecord() async throws {
        let live = try await recordLive()
        let replay = try await KeeperReplay.replay(rigLand(tick: true), initialState: RigState(), record: live.record)
        #expect(await replay.currentState().loaded == live.state.loaded)
        #expect(await replay.currentState().loaded == ["p1:a=none"])
        #expect(try await live.record.getMaxTickId() + 1 >= Int64(live.ticks), "the record holds fewer ticks than the live run stepped")
    }

    @Test("replay(record:leaving:) leaves the last ticks for the test to step")
    func replayLeavesTicks() async throws {
        let live = try await recordLive()
        let held = try await KeeperReplay.replay(rigLand(tick: true), initialState: RigState(), record: live.record, leaving: 1)
        let all = try await live.record.getMaxTickId() + 1
        #expect(await held.debugLastCommittedTickId() == all - 2, "stepped \(all - 1) of \(all) recorded tick(s)")
    }
}
