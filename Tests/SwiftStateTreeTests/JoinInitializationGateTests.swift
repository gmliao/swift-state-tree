import Foundation
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTurns
import Testing

// #546 cut 1, step 1b-2: the join flow waits for the initialization at its own first gate. The
// facade still waits before its call, so these rows send `.join` to the core directly, as a mailed
// join (1b-4) will arrive.

private struct InitGateFailure: Error {}

/// A join that didn't wait at the gate.
private struct NotParked: Error { let who: String }

private enum InitGates {
    static let keys = KeyedGates(firstKey: 1) { TestGate() }
}

@PlainData
private struct InitGateResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = Int
    let key: Int
    let fails: Bool

    func resolve(_ deps: NoServices) async throws -> Int {
        await InitGates.keys.gate(key).arrive()
        if fails { throw InitGateFailure() }
        return key
    }
}

@StateNodeBuilder
private struct InitGateState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

private func makeInitGateLand(key: Int, fails: Bool) -> LandDefinition<InitGateState> {
    Land("init-gate", using: InitGateState.self) {
        Rules {
            OnJoin { (state: inout InitGateState, ctx: LandContext) in
                state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)")
            }
            OnLeave { (state: inout InitGateState, ctx: LandContext) in
                state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)")
            }
        }
        Lifetime {
            OnInitialize().prepare { _, _ in InitGateResolver(key: key, fails: fails) } apply: { (state: inout InitGateState, _: Int?, _: LandContext) in
                state.log.append("init")
            }
        }
    }
}

@Suite("#546 1b-2: a join waits for the initialization in its flow", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct JoinInitializationGateTests {
    /// A keeper whose initialization is held in its resolver.
    private static func held(fails: Bool = false) async throws -> (keeper: LandKeeper<InitGateState>, core: LiveLandTurns, gate: TestGate) {
        let key = InitGates.keys.freshKey()
        let keeper = LandKeeper<InitGateState>( // keeper-entry: allow the row holds the initialization, which the harness waits for
            definition: makeInitGateLand(key: key, fails: fails), initialState: InitGateState(), autoStartLoops: false,
            landID: "init-gate:\(UUID().uuidString)")
        let gate = InitGates.keys.gate(key)
        try #require(await gate.waitForArrivals(1), "the initialization never ran")
        return (keeper, try #require(keeper.liveTurns), gate)
    }

    /// `join`'s answer, or a note that it never came: a lost release must not hang the row.
    private static func answer(_ join: Task<String, Never>) async -> String {
        guard case .finished(.success(let answer)) = await raceDeadline(.seconds(10), { await join.value }) else { return "never answered" }
        return answer
    }

    /// Sends the core's `.join` and returns once it waits at the gate.
    private static func park(_ player: String, _ client: String, on core: LiveLandTurns, behind waiting: Int) async throws -> Task<String, Never> {
        let call = KeeperJoinCall(session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID(client),
                                  sessionID: SessionID("s-\(client)"), services: LandServices(), admitThroughTransport: false)
        let join = Task { () -> String in
            do {
                guard case let .join(result) = try await core.callNoted(.join(call), cancellation: .ignoresCancel) else { return "not a join's reply" }
                return try result.get().decision == .allow ? "joined" : "not joined"
            } catch {
                return "\(error)"
            }
        }
        let parked = await raceDeadline(.seconds(10), {
            await core.waitForSettle { view in
                view.machine.flows.records.values.count(where: { $0.waitKey == .initialized }) == waiting + 1 ? true : nil
            }
        })
        guard case .finished(.success(true?)) = parked else { throw NotParked(who: "\(player) \(client)") }
        return join
    }

    /// The parked join has no attempt record yet. Mutants: the gate always opens (the player is in
    /// before "init"); the end of the step prunes the row of a join without a record (its insert
    /// loses the services, and its resolvers' inputs are missing); the key isn't released;
    /// `hasJoinInFlight` doesn't count it (an empty land's timer could drain under it).
    @Test("a join that arrives during the initialization keeps its place, and runs after it")
    func waitsAndRuns() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let first = try await Self.park("p1", "c1", on: core, behind: 0)
        let second = try await Self.park("p2", "c2", on: core, behind: 1)
        #expect(await core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty && $0.hasJoinInFlight })
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 2, "a waiting join lost its row")
        gate.open()
        #expect(await Self.answer(first) == "joined")
        #expect(await Self.answer(second) == "joined")
        #expect(await keeper.currentState().log == ["init", "join p1 c1", "join p2 c2"])
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 0)
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    @Test("two joins of one player that waited are taken in arrival order: the later one wins")
    func laterJoinWins() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let older = try await Self.park("p1", "c1", on: core, behind: 0)
        let newer = try await Self.park("p1", "c2", on: core, behind: 1)
        gate.open()
        #expect(await Self.answer(older) == "\(JoinError.superseded)")
        #expect(await Self.answer(newer) == "joined")
        #expect(await keeper.currentState().log == ["init", "join p1 c2"])
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    /// The core releases at most 64 waits in a batch, so on a tick land a tick can come between two
    /// batches: an earlier join is in, and a later one of the same player has its intake in a flow
    /// step, not in the join's own. That player's entry is set by hand here, in place of such a
    /// tick. Mutant: `.flowStep` doesn't drive the takeovers intake started; the old entry's
    /// OnLeave never runs, and the join waits for it forever.
    @Test("an intake that waited takes over a player who is in by then")
    func takesOverAfterTheWait() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let join = try await Self.park("p1", "c2", on: core, behind: 0)
        await Self.setEntry("p1", client: "c1", on: core)
        gate.open()
        #expect(await Self.answer(join) == "joined")
        #expect(await keeper.currentState().log == ["init", "leave p1 c1", "join p1 c2"])
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    private static func setEntry(_ player: String, client: String, on core: isolated LiveLandTurns) {
        var entry = KeeperPlayerEntry()
        entry.clientID = ClientID(client)
        entry.lastSessionID = SessionID("s-\(client)")
        entry.generation = core.core.machine.entryGenerations.next()
        core.core.machine.players[PlayerID(player)] = entry
    }

    @Test("a failed initialization refuses the waiting joins landShuttingDown and leaves nothing")
    func failedInitialization() async throws {
        let (keeper, core, gate) = try await Self.held(fails: true)
        defer { gate.open() }
        let join = try await Self.park("p1", "c1", on: core, behind: 0)
        gate.open()
        #expect(await Self.answer(join) == "\(JoinError.landShuttingDown)")
        #expect(await withinHangBound { await keeper.waitUntilDrained() })
        #expect(await core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty && $0.flows.records.isEmpty })
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 0)
    }
}
