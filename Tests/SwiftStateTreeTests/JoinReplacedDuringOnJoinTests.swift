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

private func isSuperseded(_ error: (any Error)?) -> Bool {
    if case .superseded? = error as? JoinError { return true }
    return false
}

private func describe(_ error: (any Error)?) -> String {
    error.map { "threw \($0)" } ?? "returned"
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
@Suite("A join superseded during its merged resolver run, on the join flow (#860, #954 5c)", .timeLimit(.minutes(1)))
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
