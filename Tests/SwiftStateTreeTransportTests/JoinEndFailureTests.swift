import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting
import SwiftStateTurns

@StateNodeBuilder
struct JoinEndFailureState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

private func mark(_ text: String) {
    FileHandle.standardError.write(Data("P16.4-c disconnect: \(text)\n".utf8))
}

/// A user's error with an identity, so a row can check the caller got the same object.
final class CanJoinProbeError: Error, @unchecked Sendable, CustomStringConvertible {
    var description: String { "the probe's CanJoin refuses" }
}

/// What a join's caller got: the error's type and description, or the answer's player.
private enum CallerAnswer: Equatable, CustomStringConvertible {
    case returned(PlayerID?)
    case threw(type: String, description: String)

    init(_ result: Result<TransportAdapter.JoinResult?, any Error>) {
        switch result {
        case .success(let value): self = .returned(value?.playerID)
        case .failure(let error): self = .threw(type: String(reflecting: type(of: error)), description: String(describing: error))
        }
    }

    var description: String {
        switch self {
        case .returned(let player): "returned \(player.map(\.rawValue) ?? "nil")"
        case let .threw(type, description): "threw \(type): \(description)"
        }
    }
}

/// #546 B3-3d 1c-2c (P16.4-b): the keeper join's failures reach the join's caller as the same
/// error after the answer becomes plain data (`JoinEndFailure`). Each row holds the join at the
/// keeper's facade (`.join`, before its call goes in), makes the failure, releases, and checks
/// the caller's answer against today's. Green before and after 2c's change.
@Suite("#546 B3-3d 1c-2c: a keeper join's failure reaches its caller unchanged", .serialized, .timeLimit(.minutes(2)))
struct JoinEndFailureTests {
    private static func harness() async throws -> AdapterTestHarness<JoinEndFailureState> {
        let definition = Land("join-end-failure", using: JoinEndFailureState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        return try await AdapterTestHarness(definition, initialState: JoinEndFailureState(), transport: UntypedPayloadTransport(), landID: "join-end-failure")
    }

    /// Starts a join held at the keeper's facade; returns its task once it arrived there.
    private static func heldJoin(_ h: AdapterTestHarness<JoinEndFailureState>, gate: TestGate) async throws -> Task<TransportAdapter.JoinResult?, any Error> {
        await h.land.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await gate.arrive() }.hook)
        let session = SessionID("s"), client = ClientID("c")
        await h.adapter.onConnect(sessionID: session, clientID: client)
        let adapter = h.adapter
        let task = Task {
            try await adapter.admitJoin( // keeper-entry: allow a raw join held at the keeper's facade
                playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "join-end-failure"))
        }
        try #require(await gate.waitForArrivals(1), "the join never reached the keeper's facade")
        return task
    }

    // No shutdown row: `forceShutdown` waits behind a join held at the keeper's facade, so its
    // turn never applies first (run 12-15: `.shutdownTurnApplied` not reached in 60 s). The
    // land's failure closes the intake instead, and its row shows `landShuttingDown`.

    @Test("The land failed while the join is held: the closed intake throws JoinError.landShuttingDown")
    func landFailed() async throws {
        let h = try await Self.harness()
        let gate = TestGate()
        defer { gate.open() }
        let inTransit = TestGate()
        defer { inTransit.open() }
        await h.adapter.installHolds(HoldRegistry.at(.keeperJoinOutcomeBeforeReturn) { await inTransit.arrive() })
        let join = try await Self.heldJoin(h, gate: gate)
        #expect(await h.adapter.hostWork.busy == 1)
        await h.land.keeper.failLandForTesting(LandFailure(kind: .responseEncode, detail: "probe", position: LandFailurePosition(stage: .actionResponse)))
        gate.open()
        try #require(await inTransit.waitForArrivals(1))
        #expect(await h.adapter.hostWork.busy == 1)
        inTransit.open()
        let answer = CallerAnswer(await join.result)
        #expect(await h.adapter.hostWork.outstanding == 0)
        print("P16.4-c landFailed:", answer)
        #expect(answer == .threw(type: "SwiftStateTree.JoinError", description: "landShuttingDown"), "\(answer)")
        // C-M2 (Codex on 2c): a failure answers no leave by generation; the failed land's
        // teardown owns the players, so none is left behind.
        await h.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await h.land.keeper.playerCount() == 0)
    }

    /// Review M-1 on #1588: a user's error of a standard-library type (`DecodingError`) from
    /// CanJoin reaches the caller unchanged, as on main; the census of framework errors doesn't
    /// count it as the framework's (it counted every `Swift.` type before the fix).
    @Test("M-1: a CanJoin that throws a DecodingError: the caller gets that DecodingError, and nothing is kept")
    func canJoinThrowsAStandardLibraryError() async throws {
        let definition = Land("join-end-failure", using: JoinEndFailureState.self) {
            Rules {
                CanJoin { _, _, _ in throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "m-1")) }
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: JoinEndFailureState(), transport: UntypedPayloadTransport(), landID: "join-end-failure")
        let misses = CensusMisses()
        await h.adapter.setJoinEndCensusMissForTesting { misses.append($0) }
        let session = SessionID("s"), client = ClientID("c")
        await h.adapter.onConnect(sessionID: session, clientID: client)
        var caught: (any Error)?
        do {
            _ = try await h.adapter.admitJoin( // keeper-entry: allow a raw join whose CanJoin throws
                playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "join-end-failure"))
        } catch {
            caught = error
        }
        #expect(caught is DecodingError, "the caller got \(String(describing: caught))")
        #expect(misses.entries.isEmpty, "the user's error was counted as the framework's: \(misses.entries)")
        await h.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await h.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// C-M2's second row (the same on main 7d11329f6): an OnJoin resolver throws. The resolvers
    /// run before the commit, so nothing is inserted: the caller gets `.thrown`'s object, the
    /// keeper has no player and no OnJoin or OnLeave ran.
    @Test("An OnJoin resolver that throws: nothing inserted, no OnJoin or OnLeave, no player left")
    func onJoinResolverThrows() async throws {
        let definition = Land("join-end-failure", using: JoinEndFailureState.self) {
            Rules {
                OnJoin(resolvers: JoinEndThrowingResolver.self) { state, _, _ in state.joins += 1 }
                OnLeave { state, _ in state.joins -= 100 }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: JoinEndFailureState(), transport: UntypedPayloadTransport(), landID: "join-end-failure")
        let session = SessionID("s"), client = ClientID("c")
        await h.adapter.onConnect(sessionID: session, clientID: client)
        var caught: (any Error)?
        do {
            _ = try await h.adapter.admitJoin( // keeper-entry: allow a raw join whose OnJoin resolver throws
                playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "join-end-failure"))
        } catch {
            caught = error
        }
        #expect(caught is ResolverExecutionError, "the caller got \(String(describing: caught))")
        await h.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await h.land.keeper.playerCount() == 0)
        #expect(await h.land.keeper.currentState().joins == 0, "OnJoin or OnLeave ran")
        #expect(await h.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// The disconnect is lane-ordered behind the join's start, so it can't land while the join
    /// is held at the keeper's facade (run 12-15: `onDisconnect` didn't return in the hang bound,
    /// and after the release the join answered its player). A close outside the lanes can: the
    /// router's final frame and close (`sendFinalFrameAndClose`, Outbound:149), which marks the
    /// attempt closed and cancels the keeper's join (`markJoinAttemptClosed`, TA:2749).
    @Test("A close outside the lanes while the join is held: today's caller answer")
    func closeCancels() async throws {
        let h = try await Self.harness()
        let gate = TestGate()
        defer { gate.open() }
        let join = try await Self.heldJoin(h, gate: gate)
        await h.adapter.sendFinalFrameAndClose(Data("bye".utf8), kind: .text, to: SessionID("s"))
        mark("closed while held")
        gate.open()
        let answered = await withinHangBound { _ = await join.result }
        mark("join answered: \(answered)")
        try #require(answered, "the cancelled join never answered its caller")
        let answer = CallerAnswer(await join.result)
        mark("\(answer)")
        #expect(answer == .returned(nil), "\(answer)")
    }

    /// P16.4-b, corrected: a user's error isn't plain data, so the adapter keeps the object, by
    /// the attempt's identity, and the join's caller is thrown that same object (the public
    /// `performJoin`'s contract). The router answers it by its description, so its frame is the
    /// same too.
    @Test("A CanJoin that throws its own error: the caller gets the identical object, and the adapter keeps none after")
    func canJoinThrowsUserError() async throws {
        let thrown = CanJoinProbeError()
        let definition = Land("join-end-failure", using: JoinEndFailureState.self) {
            Rules {
                CanJoin { _, _, _ in throw thrown }
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: JoinEndFailureState(), transport: UntypedPayloadTransport(), landID: "join-end-failure")
        let session = SessionID("s"), client = ClientID("c")
        await h.adapter.onConnect(sessionID: session, clientID: client)
        var caught: (any Error)?
        do {
            _ = try await h.adapter.admitJoin( // keeper-entry: allow a raw join whose CanJoin throws
                playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "join-end-failure"))
        } catch {
            caught = error
        }
        #expect((caught as? CanJoinProbeError) === thrown, "the caller got \(String(describing: caught))")
        #expect(await h.adapter.joinAnswerResidueForTesting().thrown == 0, "the adapter kept the user's error after the answer")
        #expect(await h.adapter.membershipSessionIDs(for: PlayerID("p")).isEmpty)
    }
}

@PlainData
struct JoinEndThrowingOutput: ResolverOutput {}

private struct JoinEndResolverBoom: Error {}

/// An OnJoin resolver that always throws (C-M2's second row).
struct JoinEndThrowingResolver: ContextResolver {
    typealias Output = JoinEndThrowingOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinEndThrowingOutput { throw JoinEndResolverBoom() }
}

private final class CensusMisses: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ entry: String) { lock.withLock { stored.append(entry) } }
    var entries: [String] { lock.withLock { stored } }
}
