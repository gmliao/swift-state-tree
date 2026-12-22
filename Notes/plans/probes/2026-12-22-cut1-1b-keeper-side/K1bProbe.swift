// Probes P1 to P3 of Notes/plans/2026-12-22-cut1-1b-keeper-side.md. Throwaway: copied into
// Tests/SwiftStateTreeTests with the one-line hook `.flowForTesting(.endJoins)` in the keeper
// (P1.md), run, and removed.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTurns

@StateNodeBuilder
struct K1bState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
    public init() {}
}

@PlainData
struct K1bOutput: ResolverOutput { let value: Int }

private final class K1bGates: @unchecked Sendable {
    let join = TestGate(), leave = TestGate()
    static let lock = NSLock()
    nonisolated(unsafe) static var all: [String: K1bGates] = [:]
    static func of(_ id: String) -> K1bGates {
        lock.withLock { if let g = all[id] { return g }; let g = K1bGates(); all[id] = g; return g }
    }
}

struct K1bJoinResolver: ContextResolver {
    typealias Output = K1bOutput
    static func resolve(ctx: ResolverContext) async throws -> K1bOutput { await K1bGates.of(ctx.landID).join.arrive(); return K1bOutput(value: 1) }
}

struct K1bLeaveResolver: ContextResolver {
    typealias Output = K1bOutput
    static func resolve(ctx: ResolverContext) async throws -> K1bOutput { await K1bGates.of(ctx.landID).leave.arrive(); return K1bOutput(value: 1) }
}

private func k1bLand(tick: Bool, resolvers: Bool) -> LandDefinition<K1bState> {
    Land("k1b", using: K1bState.self) {
        AccessControl { UnverifiedTakeover() }
        Rules {
            if resolvers {
                OnJoin(resolvers: K1bJoinResolver.self) { s, _, ctx in s.log.append("join:\(ctx.clientID.rawValue)") }
                OnLeave(resolvers: K1bLeaveResolver.self) { s, _, ctx in s.log.append("leave:\(ctx.clientID.rawValue)") }
            } else {
                OnJoin { s, ctx in s.log.append("join:\(ctx.clientID.rawValue)") }
                OnLeave { s, ctx in s.log.append("leave:\(ctx.clientID.rawValue)") }
            }
        }
        if tick { Lifetime { Tick(every: .seconds(3600)) { _, _ in } } }
    }
}

private typealias K = LandKeeper<K1bState>

private func make(tick: Bool, resolvers: Bool) -> (K, K1bGates) {
    let id = "k1b:\(UUID().uuidString)"
    return (K(definition: k1bLand(tick: tick, resolvers: resolvers), initialState: K1bState(), autoStartLoops: false, landID: id), K1bGates.of(id)) // keeper-entry: allow a throwaway probe
}

private func join(_ k: K, _ c: String) -> Task<JoinDecision, any Error> {
    Task { try await k.join(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID(c), sessionID: SessionID(c), services: LandServices()) } // keeper-entry: allow a throwaway probe
}

private func membership(_ core: isolated LiveLandTurns) -> String {
    core.core.read { "players=\($0.players.count) attempts=\($0.membership.joinAttempts.count) reservations=\($0.membership.rejoinReservations.count) leavesInFlight=\($0.membership.leavesInFlight.count) pendingItems=\($0.pendingItems.count)" }
}

private func waits(_ core: isolated LiveLandTurns) -> Int { core.store.withSide { $0.coreInputReplies.waits.count } }

private func outcome<T>(_ t: Task<T, any Error>, _ bound: Duration = .seconds(2)) async -> String {
    switch await raceDeadline(bound, { await t.result }) {
    case .finished(.success(.success(let v))): "answered \(v)"
    case .finished(.success(.failure(let e))): "threw \(e)"
    case .finished(.failure(let e)): "race threw \(e)"
    case .timedOut: "no answer in \(bound)"
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct K1bProbe {
    @Test func p1TickParked() async throws {
        let (k, _) = make(tick: true, resolvers: false)
        let j = join(k, "c1")
        try #require(await k.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        let core = try #require(k.liveTurns)
        print("P1 tick-parked before:", await membership(core))
        await k.testPort.flow(.endJoins)
        print("P1 tick-parked after the end, no tick:", await outcome(j), "|", await membership(core))
        await k.stepTickOnce() // keeper-entry: allow a throwaway probe
        await k.stepTickOnce() // keeper-entry: allow a throwaway probe
        print("P1 tick-parked after two ticks:", await membership(core), "log", await k.currentState().log)
    }

    @Test func p1Resolver() async throws {
        let (k, g) = make(tick: false, resolvers: true)
        defer { g.join.open(); g.leave.open() }
        let j = join(k, "c1")
        try #require(await g.join.waitForArrivals(1))
        let core = try #require(k.liveTurns)
        print("P1 resolver before:", await membership(core))
        await k.testPort.flow(.endJoins)
        print("P1 resolver after the end, still held:", await outcome(j), "|", await membership(core), await k.testPort.standing())
        g.join.open()
        print("P1 resolver settle after its release:", await k.testPort.settle(within: .seconds(5)), "|", await membership(core), "log", await k.currentState().log)
    }

    @Test func p1TakeoverGate() async throws {
        let (k, g) = make(tick: false, resolvers: true)
        g.join.open()
        defer { g.leave.open() }
        print("P1 gate first join:", await outcome(join(k, "c1")))
        let j = join(k, "c2")
        try #require(await g.leave.waitForArrivals(1))
        let core = try #require(k.liveTurns)
        print("P1 gate before:", await membership(core))
        await k.testPort.flow(.endJoins)
        print("P1 gate after the end, the old leave held:", await outcome(j), "|", await membership(core))
        g.leave.open()
        print("P1 gate settle after the leave's release:", await k.testPort.settle(within: .seconds(5)), "|", await membership(core), "log", await k.currentState().log)
        print("P1 gate a later join:", await outcome(join(k, "c3")), "log", await k.currentState().log)
    }

    /// P2: a leave's input-turn wait when the core ends without a drain.
    @Test func p2WaitAtTheCoresEnd() async throws {
        let (k, _) = make(tick: false, resolvers: false)
        print("P2 join:", await outcome(join(k, "c1")))
        let core = try #require(k.liveTurns)
        print("P2 freeze:", await k.debugDrain(generation: 1, timeout: .seconds(5)))
        let l = Task { try await k.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1")) } // keeper-entry: allow a throwaway probe
        for _ in 0 ..< 200 { if await waits(core) > 0 { break }; await Task.yield() }
        print("P2 waits while frozen:", await waits(core), "|", await membership(core), "settle now", await k.testPort.settle(within: .milliseconds(200)))
        let ended = try? await core.callNoted(.endCoreForTesting, cancellation: .ignoresCancel)
        print("P2 core ended:", ended != nil, "leave caller:", await outcome(l), "| waits left in the table:", await waits(core))
    }

    /// P2b: the same wait when the land ends by a forced shutdown (production's end).
    @Test func p2WaitAtAForcedShutdown() async throws {
        let (k, _) = make(tick: false, resolvers: false)
        print("P2b join:", await outcome(join(k, "c1")))
        let core = try #require(k.liveTurns)
        print("P2b freeze:", await k.debugDrain(generation: 1, timeout: .seconds(5)))
        let l = Task { try await k.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1")) } // keeper-entry: allow a throwaway probe
        for _ in 0 ..< 200 { if await waits(core) > 0 { break }; await Task.yield() }
        print("P2b waits while frozen:", await waits(core))
        await k.forceShutdown() // keeper-entry: allow a throwaway probe
        print("P2b after the shutdown, leave caller:", await outcome(l), "| waits left in the table:", await waits(core), "log", await k.currentState().log)
    }

    /// P3: a leave made while the land drains: what the keeper answers today, entry gone or not.
    @Test func p3LeaveAfterTheDrain() async throws {
        let (k, _) = make(tick: false, resolvers: false)
        print("P3 join:", await outcome(join(k, "c1")))
        await k.forceShutdown() // keeper-entry: allow a throwaway probe
        let core = try #require(k.liveTurns)
        print("P3 after the shutdown:", await membership(core))
        let l = Task { try await k.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1")) } // keeper-entry: allow a throwaway probe
        print("P3 a leave after the shutdown:", await outcome(l), "drops", await k.leaveDrops)
    }
}
