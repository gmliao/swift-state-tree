// Tests/SwiftStateTreeTransportTests/TickJoinWaitAdapterTests.swift
//
// A tick land's join at the adapter, while it waits for its tick (#1329, item 3): a disconnect
// voids the join, and the client gets nothing more. `KeeperJoinFlowTests` covers the keeper's own
// cancel; this is the adapter-level row.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
import SwiftStateTurnsTesting
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct TickJoinWaitAdapterState: StateNodeProtocol {
    @Sync(.broadcast)
    var joined: [String] = []
}

private func tickJoinWaitAdapterLand() -> LandDefinition<TickJoinWaitAdapterState> {
    Land("tick-join-wait-adapter", using: TickJoinWaitAdapterState.self) {
        Rules {
            OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) }
        }
        Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
    }
}

@Suite("A tick land's join at the adapter, while it waits for its tick (#1329)", .timeLimit(.minutes(5)))
struct TickJoinWaitAdapterTests {
    @Test("a disconnect while the join waits for its tick voids the join: no member, and the client gets nothing more")
    func disconnectVoidsTheWaitingJoin() async throws {
        let transport = SessionRecordingTransport()
        let harness = try await AdapterTestHarness(
            tickJoinWaitAdapterLand(), initialState: TickJoinWaitAdapterState(), transport: transport)
        let keeper = harness.keeper
        let session = SessionID("s1")
        let call = harness.begin(join: "p1", session: session.rawValue)
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the join didn't reach the keeper")
        #expect(await transport.messages(for: session).isEmpty, "the client was answered before the tick")

        await harness.adapter.onDisconnect(sessionID: session, clientID: ClientID(session.rawValue))
        // The join's tick: the keeper sees the disconnect's cancel there, and the join is void.
        let reply = await raceDeadline(testHangBound) { try await harness.reply(of: call, within: .ticks(2)) }
        // The voided join's caller gets no result. `reply(of:within:)` throws `HarnessFailure`
        // when the call never ended, so that is a failure here, not a void.
        switch reply {
        case .finished(.success(nil)):
            break
        case .finished(.success(let result?)):
            Issue.record("the disconnected join was answered: \(result)")
        case .finished(.failure(let failure as HarnessFailure)):
            Issue.record("the disconnected join's call never ended: \(failure)")
        case .finished(.failure(let error)):
            Issue.record("the disconnected join ended with \(type(of: error)): \(error)")
        default:
            Issue.record("the disconnected join's call never ended: \(reply)")
        }
        #expect(await keeper.playerCount() == 0, "the voided join inserted its player")
        #expect(try await harness.land.state.joined.isEmpty, "the voided join's OnJoin ran")
        #expect(await transport.messages(for: session).isEmpty, "the disconnected client got a frame")
        try await harness.land.finish()
    }
}
