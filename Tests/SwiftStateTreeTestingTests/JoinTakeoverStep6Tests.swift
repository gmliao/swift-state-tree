// Tests/SwiftStateTreeTestingTests/JoinTakeoverStep6Tests.swift
//
// #1097 step 6, red first: who may take over a player's live entry, and what a second
// unverified join gets while a first attempt is active (§4.7.3 of
// Notes/plans/2026-12-05-concrete-keeper-actor.md). Driven through the keeper's test harness:
// a tick is stepped only at a settled point.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct TakeoverState: StateNodeProtocol {
    /// "<client>@<tick>" for each join's OnJoin, in order.
    @Sync(.broadcast)
    var joined: [String] = []
    /// "<client>@<tick>" for each leave's OnLeave, in order.
    @Sync(.broadcast)
    var left: [String] = []

    public init() {}
}

/// Counts the join resolver's runs per land.
enum TakeoverLoads {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: [String]] = [:]

    static func note(_ landID: String, client: String) { lock.withLock { counts[landID, default: []].append(client) } }
    static func clients(_ landID: String) -> [String] { lock.withLock { counts[landID] ?? [] } }
}

/// The join's resolver (today OnJoin's): notes that it ran, and for which client.
struct TakeoverLoadResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue {
        TakeoverLoads.note(ctx.landID, client: ctx.clientID.rawValue)
        return RigValue(value: ctx.clientID.rawValue)
    }
}

/// A leave's resolver, so a leave has a run for the OnLeave hold to park.
struct TakeoverSaveResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue { RigValue(value: ctx.clientID.rawValue) }
}

/// The takeover land with a resolver on its OnLeave.
func takeoverLandWithALeaveResolver(unverifiedTakeover: Bool) -> LandDefinition<TakeoverState> {
    Land("takeover-step6-leave", using: TakeoverState.self) {
        AccessControl {
            UnverifiedTakeover(unverifiedTakeover)
        }
        Rules {
            OnJoin(resolvers: TakeoverLoadResolver.self) { state, _, ctx in
                state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
            OnLeave(resolvers: TakeoverSaveResolver.self) { state, _, ctx in
                state.left.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

/// Gates for the decision cases, keyed by land: CanJoin's resolver waits on its land's gate
/// when the joining client is "held".
enum TakeoverGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]

    nonisolated(unsafe) private static var admitRuns: [String: Int] = [:]

    /// Counts a run of CanJoin's resolver on the land.
    static func noteAdmitRun(_ landID: String) { lock.withLock { admitRuns[landID, default: 0] += 1 } }

    /// How many times CanJoin's resolver ran on the land.
    static func admitRunCount(_ landID: String) -> Int { lock.withLock { admitRuns[landID] ?? 0 } }

    static func gate(for landID: String) -> TestGate {
        lock.withLock {
            if let gate = gates[landID] { return gate }
            let gate = TestGate()
            gates[landID] = gate
            return gate
        }
    }
}

struct TakeoverJoinFailed: Error {}

/// CanJoin's resolver: counts its runs by land; the client "held" waits on the land's gate.
struct TakeoverAdmitResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue {
        TakeoverGates.noteAdmitRun(ctx.landID)
        if ctx.clientID.rawValue == "held" { await TakeoverGates.gate(for: ctx.landID).arrive() }
        return RigValue(value: "ok")
    }
}

/// OnJoin's resolver: fails for the client "bad", after the attempt published its token.
struct TakeoverFailingLoadResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue {
        if ctx.clientID.rawValue == "bad" { throw TakeoverJoinFailed() }
        return RigValue(value: ctx.clientID.rawValue)
    }
}

/// Lands that say nothing about takeovers (no `UnverifiedTakeover`), for the default and for the
/// decision's check. Tickless.
/// - `admitResolver`: CanJoin has a resolver, so the decision runs after an await.
/// - `failingLoad`: OnJoin's resolver fails for the client "bad".
func takeoverDefaultLand(admitResolver: Bool = false, failingLoad: Bool = false) -> LandDefinition<TakeoverState> {
    Land("takeover-step6-default", using: TakeoverState.self) {
        Rules {
            if admitResolver {
                CanJoin(resolvers: TakeoverAdmitResolver.self) { _, session, _, _ in
                    .allow
                }
            }
            if failingLoad {
                OnJoin(resolvers: TakeoverFailingLoadResolver.self) { state, _, ctx in
                    state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
                }
            } else {
                OnJoin { state, ctx in
                    state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
                }
            }
            OnLeave { state, ctx in
                state.left.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
        }
    }
}

func takeoverLand(tick: Bool, unverifiedTakeover: Bool = false, destroyAfter: Duration? = nil) -> LandDefinition<TakeoverState> {
    Land("takeover-step6", using: TakeoverState.self) {
        AccessControl {
            UnverifiedTakeover(unverifiedTakeover)
        }
        Rules {
            OnJoin(resolvers: TakeoverLoadResolver.self) { state, _, ctx in
                state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
            OnLeave { state, ctx in
                state.left.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
        }
        if tick, let destroyAfter {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                DestroyWhenEmpty(after: destroyAfter)
            }
        } else if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

/// The takeover land whose CanJoin refuses the client "deny" (q954deny on #954).
func takeoverLandRefusingInCanJoin(tick: Bool) -> LandDefinition<TakeoverState> {
    Land("takeover-step6-canjoin-refuses", using: TakeoverState.self) {
        Rules {
            CanJoin { _, session, ctx in
                if ctx.clientID.rawValue == "deny" { throw JoinError.custom("denied") }
                return .allow
            }
            OnJoin { state, ctx in
                state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
            OnLeave { state, ctx in
                state.left.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

/// A leave's resolver that waits on its land's leave gate.
struct TakeoverHeldSaveResolver: ContextResolver {
    typealias Output = RigValue

    static func resolve(ctx: ResolverContext) async throws -> RigValue {
        await TakeoverGates.gate(for: "\(ctx.landID):leave").arrive()
        return RigValue(value: ctx.clientID.rawValue)
    }
}

/// A tickless land with a short empty-room timer, whose OnLeave has a resolver that waits.
func ticklessLandWithAHeldLeave(destroyAfter: Duration) -> LandDefinition<TakeoverState> {
    Land("takeover-step6-held-leave", using: TakeoverState.self) {
        Rules {
            OnJoin(resolvers: TakeoverLoadResolver.self) { state, _, ctx in
                state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
            OnLeave(resolvers: TakeoverHeldSaveResolver.self) { state, _, ctx in
                state.left.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
        }
        Lifetime {
            DestroyWhenEmpty(after: destroyAfter)
        }
    }
}

/// Holds a keeper's empty-room timer firings at `.destroyTimerFired`: the first one passes (its
/// gate is open), every later one waits on `later`. A test reads the timer's slot while a later
/// firing is held, so the read doesn't race the firing it reads.
private final class TakeoverTimerHolds: @unchecked Sendable {
    let later = TestGate()
    private let lock = NSLock()
    private var arrivals = 0

    func hold() async {
        let index = lock.withLock { () -> Int in
            arrivals += 1
            return arrivals
        }
        if index > 1 { await later.arrive() }
    }

    func install(on keeper: LandKeeper<TakeoverState>) async {
        await keeper.installHolds { [self] point in
            guard point == .destroyTimerFired else { return }
            await hold()
        }
    }
}

@Suite("#1097 step 6: takeover eligibility", .timeLimit(.minutes(5)))
struct JoinTakeoverStep6Tests {
    /// A land with p1 joined as the client "a", verified, and its OnJoin applied.
    private func land(tick: Bool, unverifiedTakeover: Bool = false) async throws -> (land: KeeperTestHarness<TakeoverState>, landID: String) {
        let landID = "takeover-step6:\(tick ? "tick" : "tickless"):\(UUID().uuidString)"
        let land = try await KeeperTestHarness(
            takeoverLand(tick: tick, unverifiedTakeover: unverifiedTakeover), initialState: TakeoverState(), landID: landID)
        try await land.join("p1", client: "a", verified: true)
        try await land.advance(until: "p1's OnJoin as a", within: .ticks(2)) { $0.joined.count == 1 }
        return (land, landID)
    }

    // MARK: §4.7.3, eligibility at intake

    @Test("an unverified join of a player with a live entry is refused alreadyJoined, and nothing is displaced", arguments: [false, true])
    func unverifiedRejoinOfALiveEntryIsRefused(tick: Bool) async throws {
        let (land, landID) = try await land(tick: tick)
        do {
            try await land.join("p1", client: "b")
            Issue.record("an unverified session took over p1's live entry")
        } catch let refusal as JoinError {
            guard case .alreadyJoined = refusal else {
                Issue.record("refused with \(refusal)")
                return
            }
        }
        if tick { try await land.advance(ticks: 1) }
        #expect(try await land.state.left.isEmpty, "the old session was removed")
        #expect(await land.keeper.playerCount() == 1)
        #expect(TakeoverLoads.clients(landID) == ["a"], "the refused join's resolver ran")
        try await land.finish()
    }

    @Test("a verified join of a player with a live entry takes over", arguments: [false, true])
    func verifiedRejoinTakesOver(tick: Bool) async throws {
        let (land, _) = try await land(tick: tick)
        try await land.join("p1", client: "b", verified: true)
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(try await land.state.left.count == 1)
        #expect(await land.keeper.playerCount() == 1)
        try await land.finish()
    }

    /// The maintainer's decision q954deny (#954): a takeover retires the old session before the
    /// new one's CanJoin, which then reads the state after the old OnLeave (#1097 step 6). A
    /// refusal there leaves the player with no session; a land that must keep the running
    /// session refuses the second device before the join reaches it.
    @Test("a verified takeover that CanJoin refuses leaves the player with no session, after the old OnLeave", .enabled(if: KeeperJoinPath.current == .flow, "the drive path runs CanJoin before the kick, and its refusal keeps the old session; F2 deletes it"), arguments: [false, true])
    func takeoverRefusedInCanJoinLeavesNoSession(tick: Bool) async throws {
        let land = try await KeeperTestHarness(
            takeoverLandRefusingInCanJoin(tick: tick), initialState: TakeoverState(),
            landID: "takeover-canjoin-refuses:\(tick ? "tick" : "tickless"):\(UUID().uuidString)")
        try await land.join("p1", client: "a", verified: true)
        try await land.advance(until: "p1's OnJoin as a", within: .ticks(2)) { $0.joined.count == 1 }
        do {
            try await land.join("p1", client: "deny", verified: true)
            Issue.record("CanJoin's refusal didn't refuse the takeover")
        } catch let refusal as JoinError {
            #expect("\(refusal)".contains("denied"), "refused with \(refusal)")
        }
        if tick { try await land.advance(ticks: 1) }
        #expect(try await land.state.left.map { String($0.prefix(1)) } == ["a"], "the old session's OnLeave didn't run")
        #expect(try await land.state.joined.map { String($0.prefix(1)) } == ["a"])
        #expect(await land.keeper.playerCount() == 0, "the player kept a session")
        try await land.finish()
    }

    @Test("with the land's opt-in, an unverified join takes over by name", arguments: [false, true])
    func unverifiedRejoinWithTheOptIn(tick: Bool) async throws {
        let (land, _) = try await land(tick: tick, unverifiedTakeover: true)
        try await land.join("p1", client: "b")
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(try await land.state.left.count == 1)
        try await land.finish()
    }

    // MARK: §4.7.3, the default and the decision's check

    private func refusedAlreadyJoined(_ what: String, _ join: () async throws -> Void) async {
        do {
            try await join()
            Issue.record("\(what): the join wasn't refused")
        } catch JoinError.alreadyJoined {
        } catch {
            Issue.record("\(what): refused with \(error)")
        }
    }

    @Test("a land that says nothing about takeovers refuses an unverified join of a joined player")
    func theDefaultRefuses() async throws {
        let land = try await KeeperTestHarness(takeoverDefaultLand(), initialState: TakeoverState(), landID: "takeover-default:\(UUID().uuidString)")
        try await land.join("p1", client: "a", verified: true)
        await refusedAlreadyJoined("p1 as b") { try await land.join("p1", client: "b") }
        #expect(try await land.state.left.isEmpty)
        #expect(try await land.state.joined.map { String($0.prefix(1)) } == ["a"])
        try await land.finish()
    }

    /// The refusal at intake comes before CanJoin: a join that can't succeed runs none of the
    /// land's code and none of its resolvers' work (a lookup, a rate limit's count). The decision
    /// repeats the check, so only this count tells the intake's refusal from the decision's.
    @Test("an unverified join of a joined player is refused before CanJoin's resolver runs")
    func refusedAtIntakeRunsNoCanJoin() async throws {
        let landID = "takeover-intake:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(takeoverDefaultLand(admitResolver: true), initialState: TakeoverState(), landID: landID)
        try await land.join("p1", client: "a", verified: true)
        #expect(TakeoverGates.admitRunCount(landID) == 1, "the first join ran CanJoin's resolver once")
        await refusedAlreadyJoined("p1 as b") { try await land.join("p1", client: "b") }
        #expect(TakeoverGates.admitRunCount(landID) == 1, "the refused join ran CanJoin's resolver")
        #expect(try await land.state.left.isEmpty)
        try await land.finish()
    }

    /// The await between intake and the decision: an unverified join passes intake while the
    /// player is absent; the player joins while its CanJoin resolver runs.
    @Test("a player who joins while an unverified join's CanJoin resolver runs isn't pushed out by it", arguments: [true, false])
    func entryAppearingDuringCanJoinIsKept(interveningVerified: Bool) async throws {
        let landID = "takeover-window:\(UUID().uuidString)"
        let keeper = LandKeeper<TakeoverState>(definition: takeoverDefaultLand(admitResolver: true), initialState: TakeoverState(), landID: landID)
        let gate = TakeoverGates.gate(for: landID)
        defer { gate.open() }
        let unverified = Task {
            try await keeper.join(session: PlayerSession(playerID: "p1"), clientID: ClientID("held"), sessionID: SessionID("held"), services: LandServices())
        }
        #expect(await gate.waitForArrivals(1), "the unverified join never reached its CanJoin resolver")
        #expect(await keeper.playerCount() == 0)
        if KeeperJoinPath.current == .flow {
            // On the join flow (#954 5c) the held join's claim is taken at its intake (Review on
            // F1). A later unverified join of p1 is refused alreadyJoined, and the held one joins;
            // a verified join still takes the name, and the claim ends superseded. Nobody is
            // kicked either way.
            if interveningVerified {
                _ = try await keeper.join(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
                gate.open()
                do {
                    _ = try await unverified.value
                    Issue.record("the unverified join took over the verified player")
                } catch JoinError.superseded {
                } catch {
                    Issue.record("the held claim ended with \(error), not superseded")
                }
            } else {
                await refusedAlreadyJoined("p1 as a, during the held claim") {
                    _ = try await keeper.join(session: PlayerSession(playerID: "p1"), clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
                }
                gate.open()
                guard case .allow = try await unverified.value else {
                    Issue.record("the held unverified join wasn't admitted"); await keeper.forceShutdown(); return
                }
            }
            let state = await keeper.currentState()
            #expect(state.left.isEmpty, "a session was kicked")
            #expect(state.joined.map { String($0.prefix(1)) } == [interveningVerified ? "a" : "h"])
            await keeper.forceShutdown()
            return
        }
        // The player joins meanwhile, by a server-named join or by name: the held join's token
        // isn't published yet, so either is let in, and its attempt has ended by the release.
        _ = try await keeper.join(session: PlayerSession(playerID: "p1", isVerified: interveningVerified), clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
        #expect(await keeper.latestJoinArrivalsForTesting().isEmpty)
        gate.open()
        do {
            _ = try await unverified.value
            Issue.record("the unverified join took over the player who joined meanwhile")
        } catch JoinError.alreadyJoined {
        } catch {
            Issue.record("refused with \(error)")
        }
        let state = await keeper.currentState()
        #expect(state.left.isEmpty, "p1's session was kicked")
        #expect(state.joined.map { String($0.prefix(1)) } == ["a"])
        // A keeper built by hand is ended by hand (the harness's `finish` does it elsewhere).
        await keeper.forceShutdown()
    }

    /// The arrival token is what refuses now, so one left behind would refuse that player's
    /// unverified joins for the land's life.
    @Test("a claim ends with its attempt: after an unverified join fails past its decision, a later one joins")
    func aFailedAttemptLeavesNoClaim() async throws {
        let land = try await KeeperTestHarness(takeoverDefaultLand(failingLoad: true), initialState: TakeoverState(), landID: "takeover-claim:\(UUID().uuidString)")
        do {
            try await land.join("p1", client: "bad")
            Issue.record("the join whose resolver fails was answered")
        } catch {
            // The resolver's failure, as the keeper wraps it.
            #expect("\(error)".contains("TakeoverJoinFailed"), "failed with \(error)")
        }
        #expect(await land.keeper.latestJoinArrivalsForTesting().isEmpty)
        guard case .allow = try await land.join("p1", client: "d") else {
            Issue.record("the later join was denied")
            return
        }
        #expect(try await land.state.joined.map { String($0.prefix(1)) } == ["d"])
        try await land.finish()
    }

    // MARK: §4.7.3, an attempt's claim against a second unverified join

    /// p1 joined as "a"; its ordinary leave is parked on the OnLeave hold, so p1 has no entry
    /// and a leave in flight. A join by name then waits behind that leave: an active attempt
    /// with no entry yet.
    private func landWithALeaveInFlight(unverifiedTakeover: Bool) async throws -> (land: KeeperTestHarness<TakeoverState>, landID: String, leave: Task<Void, any Error>) {
        let landID = "takeover-step6-leave:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(
            takeoverLandWithALeaveResolver(unverifiedTakeover: unverifiedTakeover), initialState: TakeoverState(), landID: landID)
        try await land.join("p1", client: "a", verified: true)
        try await land.advance(until: "p1's OnJoin as a", within: .ticks(2)) { $0.joined.count == 1 }
        land.hold(.onLeave)
        let parked = HarnessGate()
        land.onBeforeParkNote { _ in parked.open() }
        let keeper = land.keeper
        // The test's own call: ordered by the park below before anything else is begun.
        let leave = Task { try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a")) }
        await parked.wait()
        land.onBeforeParkNote(nil)
        #expect(await land.settle() == .settled)
        #expect(await land.keeper.playerCount() == 0)
        return (land, landID, leave)
    }

    @Test("a second unverified join while the first waits behind a leave is refused alreadyJoined; the first joins")
    func firstUnverifiedAttemptKeepsItsClaim() async throws {
        let (land, landID, leave) = try await landWithALeaveInFlight(unverifiedTakeover: false)
        let first = land.begin(join: "p1", client: "b")
        #expect(await land.settle() == .settled)
        #expect(!first.isEnded)
        do {
            try await land.join("p1", client: "c")
            Issue.record("a second unverified join superseded the first")
        } catch let refusal as JoinError {
            guard case .alreadyJoined = refusal else {
                Issue.record("refused with \(refusal)")
                return
            }
        }
        await land.release(.onLeave)
        try await leave.value
        guard case .allow = try await land.reply(of: first, within: .ticks(4)) else {
            Issue.record("the first join was denied")
            return
        }
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(TakeoverLoads.clients(landID) == ["a", "b"], "the refused join's resolver ran, or the first one's didn't")
        try await land.finish()
    }

    @Test("an unverified join while a verified attempt waits behind a leave is refused; the verified one joins")
    func verifiedAttemptKeepsItsClaim() async throws {
        let (land, landID, leave) = try await landWithALeaveInFlight(unverifiedTakeover: false)
        let first = land.begin(join: "p1", client: "b", verified: true)
        #expect(await land.settle() == .settled)
        #expect(!first.isEnded)
        await refusedAlreadyJoined("p1 as c") { try await land.join("p1", client: "c") }
        await land.release(.onLeave)
        try await leave.value
        guard case .allow = try await land.reply(of: first, within: .ticks(4)) else {
            Issue.record("the verified join was denied")
            return
        }
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(TakeoverLoads.clients(landID) == ["a", "b"])
        try await land.finish()
    }

    @Test("with the land's opt-in, a second unverified join supersedes the first (newest wins)")
    func optInKeepsNewestWins() async throws {
        let (land, landID, leave) = try await landWithALeaveInFlight(unverifiedTakeover: true)
        let first = land.begin(join: "p1", client: "b")
        #expect(await land.settle() == .settled)
        let second = land.begin(join: "p1", client: "c")
        #expect(await land.settle() == .settled)
        await land.release(.onLeave)
        try await leave.value
        guard case .allow = try await land.reply(of: second, within: .ticks(4)) else {
            Issue.record("the newer join was denied")
            return
        }
        do {
            _ = try await land.reply(of: first, within: .ticks(2))
            Issue.record("the older join wasn't superseded")
        } catch is HarnessFailure {
            Issue.record("the older join never ended")
        } catch JoinError.superseded {}
        try await land.advance(until: "p1's OnJoin as c", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(TakeoverLoads.clients(landID) == ["a", "c"])
        try await land.finish()
    }

    @Test("a verified join supersedes an unverified attempt that waits behind a leave")
    func verifiedSupersedesAnUnverifiedAttempt() async throws {
        let (land, landID, leave) = try await landWithALeaveInFlight(unverifiedTakeover: false)
        let first = land.begin(join: "p1", client: "b")
        #expect(await land.settle() == .settled)
        let second = land.begin(join: "p1", client: "c", verified: true)
        #expect(await land.settle() == .settled)
        await land.release(.onLeave)
        try await leave.value
        guard case .allow = try await land.reply(of: second, within: .ticks(4)) else {
            Issue.record("the verified join was denied")
            return
        }
        do {
            _ = try await land.reply(of: first, within: .ticks(2))
            Issue.record("the unverified join wasn't superseded")
        } catch is HarnessFailure {
            Issue.record("the unverified join never ended")
        } catch JoinError.superseded {}
        try await land.advance(until: "p1's OnJoin as c", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(TakeoverLoads.clients(landID) == ["a", "c"])
        try await land.finish()
    }

    // MARK: §4.7.1, the takeover waits for the leave's end

    /// On a tick land with its loops off the old session's leave input waits for a tick. The
    /// takeover's join starts its prepare only after that leave applied, so at the settled point
    /// before the tick its resolver hasn't run, and its OnJoin applies in a later tick than the
    /// leave's.
    @Test("a takeover's resolver starts only after the old session's leave applied, and its join applies in a later tick")
    func takeoverWaitsForTheLeavesApply() async throws {
        let (land, landID) = try await land(tick: true)
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        // Settled: the leave is queued for a tick, and nothing can run without one.
        #expect(try await land.state.left.isEmpty)
        #expect(TakeoverLoads.clients(landID) == ["a"], "the takeover's resolver ran before the old session's leave applied")
        #expect(!rejoin.isEnded)
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        let state = try await land.state
        #expect(state.left.count == 1)
        let leftAt = state.left.last.flatMap { Int($0.split(separator: "@").last ?? "") } ?? -1
        let joinedAt = state.joined.last.flatMap { Int($0.split(separator: "@").last ?? "") } ?? -1
        #expect(joinedAt > leftAt, "the join (tick \(joinedAt)) and the leave (tick \(leftAt)) shared a tick turn")
        try await land.finish()
    }

    // MARK: The empty-room timer during a takeover (the plan's MF7)

    /// A keeper built by hand, its loops off: the harness refuses a land with `DestroyWhenEmpty`
    /// (a wall-clock timer), and these cases are about that timer. p1 is joined as "a", and a
    /// verified takeover as "b" waits for the kick's leave, which needs a tick nobody stepped.
    private func soleTakeoverWaitingForItsTick(_ holds: TakeoverTimerHolds = TakeoverTimerHolds()) async throws -> (LandKeeper<TakeoverState>, Task<JoinDecision, any Error>)? {
        let keeper = LandKeeper<TakeoverState>(
            definition: takeoverLand(tick: true, destroyAfter: .milliseconds(1)), initialState: TakeoverState(),
            autoStartLoops: false, landID: "takeover-timer:\(UUID().uuidString)"
        )
        await holds.install(on: keeper)
        // On the join flow a tick land's join commits at a tick (#954 5c): stepped here.
        _ = try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
        }
        let rejoin = Task {
            try await keeper.join(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices())
        }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }) else {
            Issue.record("the takeover never waited for the kick's leave")
            await keeper.forceShutdown()
            return nil
        }
        #expect(await keeper.playerCount() == 0, "control: the kick removed the only player")
        // The timer's task ends once its firing was answered: at once when it drains nothing.
        let timer = try #require(await keeper.destroyTimerForTesting(), "the queued leave of the last player arms the timer")
        guard case .finished = await raceDeadline(testHangBound, { await timer.value }) else {
            Issue.record("the timer's firing wasn't answered: it waits for a drain it started")
            return nil
        }
        return (keeper, rejoin)
    }

    /// A sole player's takeover on a tick land leaves the land with no player from the kick to
    /// the tick that applies the kick's OnLeave; the join's reservation stands for the player
    /// meanwhile. The empty-room timer armed when the OnLeave is queued fires in that window
    /// when it is shorter than the tick, and must do nothing.
    @Test("a sole player's takeover with the empty-room timer shorter than the tick: the timer's firing doesn't destroy the land while the join waits for the leave's tick")
    func emptyRoomTimerRespectsTheTakeoversReservation() async throws {
        guard let (keeper, rejoin) = try await soleTakeoverWaitingForItsTick() else { return }
        #expect(!keeper.isDraining, "the timer destroyed the land during a takeover")
        // The leave's tick; on the join flow the takeover then commits at a tick of its own.
        if keeper.testPort.joinWaitsForTick {
            #expect(await stepTicks(keeper, until: rejoin), "the takeover wasn't answered within the ticks")
        } else {
            await keeper.stepTickOnce()
        }
        guard case .finished(.success(.allow)) = await raceDeadline(testHangBound, { try await rejoin.value }) else {
            Issue.record("the takeover didn't join after the leave's tick")
            await keeper.forceShutdown()
            return
        }
        #expect(await keeper.playerCount() == 1)
        #expect(!keeper.isDraining)
        await keeper.forceShutdown()
    }

    /// The other half: that firing is spent. When the takeover then ends without inserting
    /// (its caller cancels while it waits for the leave's tick), the room is empty with no
    /// reservation, and the timer starts over once the kick's leave ends too: its OnLeave
    /// applies in the next tick (#1167: a leave in flight holds the room like a reservation).
    @Test("a sole player's takeover abandoned after the empty-room timer fired: the timer starts over once the kick's OnLeave applies, and the land is destroyed")
    func emptyRoomTimerStartsOverAfterAnAbandonedTakeover() async throws {
        let holds = TakeoverTimerHolds()
        defer { holds.later.open() }
        guard let (keeper, rejoin) = try await soleTakeoverWaitingForItsTick(holds) else { return }
        #expect(!keeper.isDraining, "the timer destroyed the land during a takeover")
        rejoin.cancel()
        do {
            _ = try await rejoin.value
            Issue.record("the cancelled takeover joined")
        } catch is CancellationError {
        } catch {
            Issue.record("the cancelled takeover threw \(error)")
        }
        #expect(!keeper.isDraining, "the land drained with the kick's OnLeave still queued")
        // The kick's OnLeave applies: the last leave in flight ends.
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().left.count == 1, "the kick's OnLeave never applied")
        // A second timer. Its firing is held, so the slot is read with the timer still in it:
        // once the firing drains the land, the drain's start empties the slot.
        guard await holds.later.waitForArrivals(1, within: .seconds(10)) else {
            Issue.record("no empty-room timer fired after the abandoned takeover")
            await keeper.forceShutdown()
            return
        }
        guard let second = await keeper.destroyTimerForTesting(), !second.isCancelled else {
            Issue.record("no empty-room timer is armed after the abandoned takeover")
            await keeper.forceShutdown()
            return
        }
        #expect(!keeper.isDraining, "the land is draining before the restarted timer's firing was let go")
        holds.later.open()
        // Its task ends after the drain its firing started.
        guard case .finished = await raceDeadline(testHangBound, { await second.value }) else {
            Issue.record("the second timer never ended")
            await keeper.forceShutdown()
            return
        }
        #expect(keeper.isDraining, "the empty land wasn't destroyed after the abandoned takeover")
    }

    /// The restart belongs to an ignored firing only. Here no firing was ignored: the last
    /// player's leave is still in its OnLeave resolver, so its OnLeave isn't queued and no timer
    /// is armed yet. A rejoin that waits for that leave and is cancelled must not arm one: a
    /// timer shorter than the rest of the resolver would destroy the land with the OnLeave
    /// never applied.
    @Test("a rejoin cancelled while the last player's OnLeave resolver still runs arms no empty-room timer: the OnLeave applies before the land is destroyed")
    func cancelledRejoinArmsNoTimerBeforeTheLeaveIsQueued() async throws {
        let landID = "takeover-held-leave:\(UUID().uuidString)"
        let keeper = LandKeeper<TakeoverState>(
            definition: ticklessLandWithAHeldLeave(destroyAfter: .milliseconds(1)), initialState: TakeoverState(),
            autoStartLoops: false, landID: landID
        )
        let gate = TakeoverGates.gate(for: "\(landID):leave")
        defer { gate.open() }
        let p1 = PlayerSession(playerID: "p1", isVerified: true)
        _ = try await keeper.join(session: p1, clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
        let leave = Task { try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a")) }
        try #require(await gate.waitForArrivals(1), "OnLeave's resolver never ran")
        let rejoin = Task {
            try await keeper.join(session: p1, clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices())
        }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }, "the rejoin never waited for the leave")
        rejoin.cancel()
        do {
            _ = try await rejoin.value
            Issue.record("the cancelled rejoin joined")
        } catch is CancellationError {
        } catch {
            Issue.record("the cancelled rejoin threw \(error)")
        }
        let timer = await keeper.destroyTimerForTesting()
        #expect(timer == nil || timer?.isCancelled == true, "the cancelled rejoin armed the empty-room timer while OnLeave's resolver still runs")
        // Had a timer been armed, its firing would be answered by now or soon; give it its step.
        if let timer { _ = await raceDeadline(testHangBound, { await timer.value }) }
        #expect(!keeper.isDraining, "the land is being destroyed with the OnLeave not applied")
        gate.open()
        _ = try await leave.value
        #expect(await keeper.currentState().left.count == 1, "the OnLeave never applied")
        await keeper.forceShutdown()
    }

    /// The rule isn't only a takeover's: a join waits for any leave of its player that hasn't
    /// applied. A player who leaves and joins again within one tick (a reconnect) gets the
    /// OnLeave in the next tick and the OnJoin in the one after; before step 6 both applied in
    /// the same tick. The tick each handler ran in is what the land's record carries.
    @Test("a reconnect within one tick on a tick land: the OnLeave applies in the next tick and the new OnJoin in the tick after it")
    func reconnectWithinOneTickAppliesLeaveThenJoinInSeparateTicks() async throws {
        let keeper = LandKeeper<TakeoverState>(definition: takeoverLand(tick: true), initialState: TakeoverState(), autoStartLoops: false)
        let p1 = PlayerSession(playerID: "p1", isVerified: true)
        _ = try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(session: p1, clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
        }
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().joined.count == 1, "control: the first OnJoin applied")
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a"))
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().left.isEmpty, "control: the OnLeave waits for a tick")
        let stepper = await JoinTickStepper(keeper)
        let rejoin = Task {
            try await keeper.join(session: p1, clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices())
        }
        let ticks = try await stepper.step(untilAnswered: 1, begun: 1)
        _ = try await rejoin.value
        // The leave's tick; on the join flow (#954 5c) the rejoin commits, its OnJoin applied, at
        // the next one. On drive its OnJoin is the next tick's.
        let flow = keeper.testPort.joinWaitsForTick
        #expect(ticks == (flow ? 2 : 1), "the rejoin was answered after \(ticks) tick(s): it waits for the one that applies the leave")
        #expect(await keeper.currentState().joined.count == (flow ? 2 : 1), "the new OnJoin applied in the leave's tick")
        await keeper.stepTickOnce()
        let state = await keeper.currentState()
        #expect(state.left.count == 1 && state.joined.count == 2, "\(state.left) \(state.joined)")
        let leftAt = Int(state.left.first?.split(separator: "@").last ?? "") ?? -99
        let joinedAt = Int(state.joined.last?.split(separator: "@").last ?? "") ?? -99
        #expect(state.left.first?.hasPrefix("a@") == true && state.joined.last?.hasPrefix("b@") == true, "\(state.left) \(state.joined)")
        #expect(joinedAt == leftAt + 1, "OnLeave ran in tick \(leftAt), the new OnJoin in tick \(joinedAt)")
        await keeper.forceShutdown()
    }

    /// One ignored firing, two reservations: the restart waits for the last one's end, and for
    /// the kicks' leaves to end (#1167): their OnLeave applies in the next tick.
    @Test("two takeovers abandoned after one ignored firing of the empty-room timer: the first one's end arms nothing, the kicks' OnLeave tick after the last one starts the timer over")
    func emptyRoomTimerStartsOverOnlyAtTheLastReservationsEnd() async throws {
        let keeper = LandKeeper<TakeoverState>(
            definition: takeoverLand(tick: true, destroyAfter: .milliseconds(1)), initialState: TakeoverState(),
            autoStartLoops: false, landID: "takeover-timer-two:\(UUID().uuidString)"
        )
        let holds = TakeoverTimerHolds()
        defer { holds.later.open() }
        await holds.install(on: keeper)
        @Sendable func session(_ player: String) -> PlayerSession { PlayerSession(playerID: player, isVerified: true) }
        _ = try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(session: session("p1"), clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
        }
        _ = try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(session: session("p2"), clientID: ClientID("c"), sessionID: SessionID("c"), services: LandServices())
        }
        let first = Task { try await keeper.join(session: session("p1"), clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices()) }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) })
        let second = Task { try await keeper.join(session: session("p2"), clientID: ClientID("d"), sessionID: SessionID("d"), services: LandServices()) }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p2"), count: 1) })
        #expect(await keeper.playerCount() == 0, "control: both kicks removed their players")
        let fired = try #require(await keeper.destroyTimerForTesting(), "the queued leave of the last player arms the timer")
        guard case .finished = await raceDeadline(testHangBound, { await fired.value }) else {
            Issue.record("the timer's firing wasn't answered")
            await keeper.forceShutdown()
            return
        }
        #expect(!keeper.isDraining, "the timer destroyed the land during two takeovers")

        first.cancel()
        _ = await first.result
        #expect(await keeper.destroyTimerForTesting() == fired, "the first reservation's end armed a timer while another reservation stands")
        #expect(!keeper.isDraining)

        second.cancel()
        _ = await second.result
        #expect(await keeper.destroyTimerForTesting() == fired, "the last reservation's end armed a timer while the kicks' leaves are in flight")
        #expect(!keeper.isDraining)
        // The kicks' OnLeave inputs apply: the last leave in flight ends.
        await keeper.stepTickOnce()
        // The restarted timer's firing is held, so the slot is read with the timer still in it.
        try #require(await holds.later.waitForArrivals(1, within: .seconds(10)), "the end of the last reservation and leave didn't start the timer over: no second firing")
        let restarted = try #require(await keeper.destroyTimerForTesting())
        #expect(restarted != fired, "the last reservation's end didn't start the timer over")
        #expect(!keeper.isDraining, "the land is draining before the restarted timer's firing was let go")
        holds.later.open()
        guard case .finished = await raceDeadline(testHangBound, { await restarted.value }) else {
            Issue.record("the restarted timer never ended")
            await keeper.forceShutdown()
            return
        }
        #expect(keeper.isDraining, "the empty land wasn't destroyed after both takeovers were abandoned")
    }

    /// A join that waits for a queued leave (no resolver: its OnLeave input is already
    /// appended) is answered by a shutdown, with no tick stepped.
    @Test("a rejoin that waits for a queued leave's tick is answered landShuttingDown by a shutdown, with no tick")
    func shutdownAnswersAJoinWaitingForAQueuedLeave() async throws {
        let keeper = LandKeeper<TakeoverState>(definition: takeoverLand(tick: true), initialState: TakeoverState(), autoStartLoops: false)
        let p1 = PlayerSession(playerID: "p1", isVerified: true)
        _ = try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(session: p1, clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices())
        }
        await keeper.stepTickOnce()
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a"))
        let rejoin = Task {
            try await keeper.join(session: p1, clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices())
        }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }, "the rejoin never waited for the leave")
        await keeper.forceShutdown()
        guard case .finished(.success(let result)) = await raceDeadline(testHangBound, { await rejoin.result }) else {
            Issue.record("the shutdown left the join parked")
            return
        }
        guard case .failure(let error) = result, case .landShuttingDown? = error as? JoinError else {
            Issue.record("the waiting join ended with \(result)")
            return
        }
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
    }
}

/// The takeover land with no leave handler: a leave opens no leave window.
func takeoverLandWithoutALeaveHandler(tick: Bool) -> LandDefinition<TakeoverState> {
    Land("takeover-step6-no-leave", using: TakeoverState.self) {
        Rules {
            OnJoin(resolvers: TakeoverLoadResolver.self) { state, _, ctx in
                state.joined.append("\(ctx.clientID.rawValue)@\(ctx.tickId ?? -1)")
            }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

// MARK: The leave's end during a takeover (#1097 §4.7.1, MF8)
//
// #954 step 5's regression cases (the chain plan's D61): the join as a flow must keep these.
// The third, a takeover whose leave handler has no resolvers waiting for the leave's apply on a
// tick land, is `takeoverWaitsForTheLeavesApply` above.
extension JoinTakeoverStep6Tests {
    @Test("a takeover on a land with no leave handler waits for nothing: its resolver starts at once, with no tick", arguments: [false, true])
    func takeoverWithoutALeaveHandlerProceedsAtOnce(tick: Bool) async throws {
        let landID = "takeover-step6-no-leave:\(tick ? "tick" : "tickless"):\(UUID().uuidString)"
        let land = try await KeeperTestHarness(
            takeoverLandWithoutALeaveHandler(tick: tick), initialState: TakeoverState(), landID: landID)
        try await land.join("p1", client: "a", verified: true)
        try await land.advance(until: "p1's OnJoin as a", within: .ticks(2)) { $0.joined.count == 1 }
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        // Settled with no tick stepped: the kick opened no leave window, so nothing waits.
        _ = await land.settle()
        // Mechanism (the marker map and the barrier's waiters); 5b may restate these two.
        #expect(await land.keeper.leavesInFlightForTesting().isEmpty, "a leave with no handler opened a leave window")
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        #expect(TakeoverLoads.clients(landID) == ["a", "b"], "the takeover's resolver waited for something")
        _ = try await land.reply(of: rejoin, within: .ticks(2))
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(await land.keeper.playerCount() == 1)
        try await land.finish()
    }

    @Test("the old session's own disconnect during a takeover's wait opens no second leave: one OnLeave, and the join proceeds once")
    func duplicateDisconnectDuringATakeover() async throws {
        let (land, landID) = try await land(tick: true)
        let rejoin = land.begin(join: "p1", client: "b", verified: true)
        // Settled: the kick's leave is queued for a tick, and the takeover waits for it.
        _ = await land.settle()
        let marker = await land.keeper.leavesInFlightForTesting()
        try #require(marker.count == 1 && marker[PlayerID("p1")] != nil, "control: the kick's leave is in flight: \(marker)")
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1, "control: the takeover waits for it")
        // The old session's own disconnect arrives while the kick's leave runs.
        try await land.leave("p1", client: "a")
        // Mechanism (the marker map and the barrier's waiters); 5b may restate these two.
        #expect(await land.keeper.leavesInFlightForTesting() == marker, "the disconnect opened a second leave window")
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1, "the disconnect added or released a wait")
        #expect(!rejoin.isEnded, "the disconnect answered the takeover before the leave applied")
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        let state = try await land.state
        #expect(state.left.count == 1, "OnLeave ran \(state.left.count) times: \(state.left)")
        #expect(state.left.first?.hasPrefix("a@") == true, "the leave wasn't the old session's: \(state.left)")
        #expect(state.joined.count == 2, "\(state.joined)")
        #expect(TakeoverLoads.clients(landID) == ["a", "b"], "the takeover's resolver ran more than once")
        #expect(await land.keeper.playerCount() == 1, "the disconnect removed the new session")
        try await land.finish()
    }
}

/// Steps a keeper's ticks at settled points until `task` ended, at most `maxTicks` (#954 5c). For
/// a join a `JoinTickStepper` can't count from a baseline: a takeover's join may count as
/// finished at its intake's kick.
private func stepTicks<State: StateNodeProtocol, T: Sendable>(
    _ keeper: LandKeeper<State>, until task: Task<T, any Error>, maxTicks: Int = 8
) async -> Bool {
    let ended = TaskEndFlag()
    Task { _ = await task.result; ended.set() }
    for _ in 0...maxTicks {
        guard await keeper.testPort.settle(joinsBegun: 0, within: testHangBound) == .settled else { return false }
        if ended.isSet { return true }
        await keeper.stepTickOnce()
    }
    return ended.isSet
}

private final class TaskEndFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    func set() { lock.withLock { ended = true } }
    var isSet: Bool { lock.withLock { ended } }
}
