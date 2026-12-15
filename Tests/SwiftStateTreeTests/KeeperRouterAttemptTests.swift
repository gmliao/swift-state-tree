// Tests/SwiftStateTreeTests/KeeperRouterAttemptTests.swift
//
// The keeper's intake compares the router's attempt numbers (#548): a numbered join older than
// the one that holds the player's entry is refused as stale, and a join without a number (a
// direct join) is unaffected. Every wait is capped at 2 s.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import SwiftStateTurns

@StateNodeBuilder
struct RouterAttemptState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

private func routerAttemptKeeper() -> LandKeeper<RouterAttemptState> {
    LandKeeper( // keeper-entry: allow the rows call makeJoin(routerAttempt:), which the harness has no join for
        definition: Land("router-attempt", using: RouterAttemptState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        },
        initialState: RouterAttemptState(),
        autoStartLoops: false
    )
}

/// A join of `player` on `session`, numbered `attempt` (nil: a direct join), raced at 2 s.
private func join(
    _ keeper: LandKeeper<RouterAttemptState>, _ player: String, on session: String, attempt: UInt64?
) async throws -> KeeperJoinOutcome {
    let handle = keeper.makeJoin(
        session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID("c-\(session)"),
        sessionID: SessionID(session), services: LandServices(), admitThroughTransport: false, routerAttempt: attempt)
    let raced = await raceDeadline(.seconds(2)) { try await handle.outcome() }
    guard case let .finished(result) = raced else {
        Issue.record("the join of \(player) on \(session) didn't end within 2 s: \(raced)")
        throw JoinError.landShuttingDown
    }
    return try result.get()
}

@PlainData
struct RouterAttemptHoldOutput: ResolverOutput {}

/// Holds the CanJoin resolver of a session registered here; every other session passes.
private enum RouterAttemptHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

struct RouterAttemptHoldResolver: ContextResolver {
    typealias Output = RouterAttemptHoldOutput

    static func resolve(ctx: ResolverContext) async throws -> RouterAttemptHoldOutput {
        if let gate = RouterAttemptHold.gates.registeredGate(ctx.sessionID) { await gate.arrive() }
        return RouterAttemptHoldOutput()
    }
}

private func heldResolverKeeper() -> LandKeeper<RouterAttemptState> {
    LandKeeper( // keeper-entry: allow the row calls makeJoin(routerAttempt:), which the harness has no join for
        definition: Land("router-attempt-held", using: RouterAttemptState.self) {
            Rules {
                CanJoin(resolvers: RouterAttemptHoldResolver.self) { _, _, _, _ in .allow }
                OnJoin { state, _ in state.joins += 1 }
            }
        },
        initialState: RouterAttemptState(),
        autoStartLoops: false
    )
}

@Suite("The keeper's intake compares router attempt numbers (#548)", .timeLimit(.minutes(2)))
struct KeeperRouterAttemptTests {
    @Test("A numbered join older than the entry's attempt is refused as stale; the entry stays the newer session's")
    func olderNumberedJoinIsRefused() async throws {
        let keeper = routerAttemptKeeper()
        let player = PlayerID("p1")
        let newer = try await join(keeper, "p1", on: "s-new", attempt: 2)
        #expect(newer.decision == .allow, "control: the newer join joins")
        let older = try await join(keeper, "p1", on: "s-old", attempt: 1)
        #expect(older.refusedStale, "the older attempt wasn't refused as stale: \(older)")
        #expect(await keeper.entrySession(for: player)?.sessionID == SessionID("s-new"), "the older attempt took the entry")
        _ = await raceDeadline(.seconds(2)) { await keeper.forceShutdown() }
    }

    @Test("A numbered join older than an attempt in flight (held in its CanJoin resolver) is refused as stale; the newer one joins")
    func olderThanAnInFlightAttemptIsRefused() async throws {
        let keeper = heldResolverKeeper()
        let player = PlayerID("p1")
        let newerSession = RouterAttemptHold.gates.fresh { SessionID("s-inflight-new-\($0)") }
        let held = RouterAttemptHold.gates.gate(newerSession)
        defer { held.open() }
        let newer = keeper.makeJoin(
            session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c-new"),
            sessionID: newerSession, services: LandServices(), admitThroughTransport: false, routerAttempt: 2)
        try #require(await held.waitForArrivals(1, within: .seconds(2)), "the newer join's resolver never ran")
        let older = try await join(keeper, "p1", on: "s-inflight-old", attempt: 1)
        #expect(older.refusedStale, "the older attempt wasn't refused against the attempt in flight: \(older)")
        held.open()
        let raced = await raceDeadline(.seconds(2)) { try await newer.outcome() }
        guard case let .finished(result) = raced else { Issue.record("the newer join didn't end within 2 s: \(raced)"); return }
        #expect(try result.get().decision == .allow, "the newer join didn't join")
        #expect(await keeper.entrySession(for: player)?.sessionID == newerSession)
        _ = await raceDeadline(.seconds(2)) { await keeper.forceShutdown() }
    }

    @Test("A direct join (no number) after a numbered one takes the player over, as before #548")
    func directJoinIsUnaffected() async throws {
        let keeper = routerAttemptKeeper()
        let player = PlayerID("p1")
        let numbered = try await join(keeper, "p1", on: "s-routed", attempt: 5)
        #expect(numbered.decision == .allow, "control: the numbered join joins")
        let direct = try await join(keeper, "p1", on: "s-direct", attempt: nil)
        #expect(direct.decision == .allow && !direct.refusedStale, "the direct join was refused: \(direct)")
        #expect(await keeper.entrySession(for: player)?.sessionID == SessionID("s-direct"), "the direct join didn't take the player over")
        _ = await raceDeadline(.seconds(2)) { await keeper.forceShutdown() }
    }
}
