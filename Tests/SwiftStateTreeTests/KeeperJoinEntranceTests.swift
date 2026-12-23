// #546 cut 1, 1c-3 S2: the keeper's own join through both entrances, the call and the mail.

#if DEBUG
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import Testing

@StateNodeBuilder
private struct EntranceState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

private struct LandsOwnError: Error {}

@Suite("#546 1c-3: the keeper's join by call and by mail", .timeLimit(.minutes(2)))
struct KeeperJoinEntranceTests {
    private func keeper() async -> LandKeeper<EntranceState> {
        let land = Land("entrance", using: EntranceState.self) {
            Rules {
                CanJoin { (_: EntranceState, session: PlayerSession, _: LandContext) throws -> JoinDecision in
                    switch session.playerID {
                    case "full": return .deny(reason: "full")
                    case "banned": throw JoinError.banned
                    case "own": throw LandsOwnError()
                    default: return .allow
                    }
                }
                OnJoin { (state: inout EntranceState, ctx: LandContext) in state.log.append("join \(ctx.playerID.rawValue)") }
            }
        }
        let keeper = LandKeeper(definition: land, initialState: EntranceState(), autoStartLoops: false) // keeper-entry: allow the rows are about the facade join itself
        await keeper.awaitInitialization()
        return keeper
    }

    private func answer(_ keeper: LandKeeper<EntranceState>, _ player: String) async -> String {
        do {
            let decision = try await keeper.join( // keeper-entry: allow the rows are about the facade join itself
                session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID("c-\(player)"), sessionID: SessionID("s-\(player)"), services: LandServices())
            return "\(decision)"
        } catch { return "threw \(error)" }
    }

    /// Mutant: the mode isn't read (no mail is posted); a refusal loses its reason.
    @Test("each answer is the call's, and only the mail entrance posts mail", arguments: [false, true])
    func answers(byMail: Bool) async throws {
        try await KeeperJoinEntrance.$testDefault.withValue(byMail) {
            let keeper = await keeper()
            let reads = try #require(keeper.liveTurns?.keeperBehavior.flowReads)
            let first = reads.facadeJoins.withLock { $0.lastToken }
            #expect(await answer(keeper, "p1") == "allow")
            #expect(await answer(keeper, "full") == "deny(reason: Optional(\"full\"))")
            #expect(await answer(keeper, "banned") == "threw banned")
            #expect(await answer(keeper, "own") == "threw LandsOwnError()")
            #expect(await keeper.currentState().log == ["join p1"])
            #expect(reads.facadeJoins.withLock { $0.lastToken } - first == (byMail ? 4 : 0))
            await keeper.forceShutdown()
            #expect(await answer(keeper, "p2") == "threw landShuttingDown")
            #expect(reads.facadeJoins.withLock { $0.isEmpty })
        }
    }

    /// Mutant: the mailed join begins without the facade's intake and marks; the wait never ends.
    @Test("a handle's intake and the harness's marks fire in both", arguments: [false, true])
    func marks(byMail: Bool) async throws {
        try await KeeperJoinEntrance.$testDefault.withValue(byMail) {
            let keeper = await keeper(), log = EventLog()
            keeper.testPort.attach(KeeperHarnessSeams(joinTaken: { log.append("taken \($0.rawValue)") }, joinReplied: { log.append("replied \($0.rawValue)") }))
            let handle = keeper.makeJoin(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c1"), sessionID: SessionID("s1"),
                                         services: LandServices(), admitThroughTransport: false)
            #expect(await withinHangBound { await handle.waitForIntake() })
            let outcome = try await handle.outcome()
            #expect(outcome.entryGeneration != nil)
            #expect(Set(log.events) == ["taken s1", "replied s1"] && log.events.count == 2, "\(log.events)")
            await keeper.forceShutdown()
        }
    }

    /// The adapter's calls-mode join tells the keeper itself that its attempt ended.
    @Test("a join with an attempt's end of its own always goes by call")
    func attemptsEndGoesByCall() async throws {
        try await KeeperJoinEntrance.$testDefault.withValue(true) {
            let keeper = await keeper()
            let handle = keeper.makeJoin(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c1"), sessionID: SessionID("s1"),
                                         services: LandServices(), admitThroughTransport: false, attemptEnded: { true })
            await #expect(throws: CancellationError.self) { _ = try await handle.outcome() }
            await keeper.forceShutdown()
        }
    }
}
#endif
