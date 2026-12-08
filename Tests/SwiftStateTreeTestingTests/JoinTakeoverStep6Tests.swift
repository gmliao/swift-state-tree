// Tests/SwiftStateTreeTestingTests/JoinTakeoverStep6Tests.swift
//
// #1097 step 6, red first: who may take over a player's live entry (§4.7.3 of
// Notes/plans/2026-12-05-concrete-keeper-actor.md), and the leave's end a takeover waits for
// (§4.7.1). Driven through the keeper's test harness: a tick is stepped only at a settled point.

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

func takeoverLand(tick: Bool, unverifiedTakeover: Bool = false) -> LandDefinition<TakeoverState> {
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
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

@Suite("#1097 step 6: takeover eligibility and the leave's end", .timeLimit(.minutes(5)))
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

    @Test("with the land's opt-in, an unverified join takes over by name", arguments: [false, true])
    func unverifiedRejoinWithTheOptIn(tick: Bool) async throws {
        let (land, _) = try await land(tick: tick, unverifiedTakeover: true)
        try await land.join("p1", client: "b")
        try await land.advance(until: "p1's OnJoin as b", within: .ticks(2)) { $0.joined.count == 2 }
        #expect(try await land.state.left.count == 1)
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
        } catch {}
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
        } catch {}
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
}
