// A closed land refuses an action or a client event before its payload is decoded (#1105): on a
// failed land, `landClosed` wins over the payload's decode error, on the tick path and the
// tickless one.

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct ClosedBeforeDecodeState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0
}

@Payload
struct ClosedBeforeDecodeAction: ActionPayload {
    typealias Response = ClosedBeforeDecodeAck
    let amount: Int
}

@Payload
struct ClosedBeforeDecodeAck: ResponsePayload {
    let count: Int
}

@Payload
struct ClosedBeforeDecodeEvent: ClientEventPayload {
    let amount: Int
}

/// The wire shape of both payloads with `amount` of the wrong type: it doesn't decode.
private struct WrongTypedAmount: Codable {
    let amount: String
}

private func makeDefinition(tick: Bool) -> LandDefinition<ClosedBeforeDecodeState> {
    Land(tick ? "closed-before-decode-tick" : "closed-before-decode-tickless", using: ClosedBeforeDecodeState.self) {
        ClientEvents {
            Register(ClosedBeforeDecodeEvent.self)
        }
        Rules {
            HandleAction(ClosedBeforeDecodeAction.self) { state, action, _ in
                state.count += action.amount
                return ClosedBeforeDecodeAck(count: state.count)
            }
            HandleEvent(ClosedBeforeDecodeEvent.self) { state, event, _ in
                state.count += event.amount
            }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

/// A keeper whose land failed before the input arrives (no timing: the failure is applied before
/// `failLandForTesting` returns).
private func failedKeeper(tick: Bool) async throws -> LandKeeper<ClosedBeforeDecodeState> {
    let keeper = LandKeeper<ClosedBeforeDecodeState>(
        definition: makeDefinition(tick: tick),
        initialState: ClosedBeforeDecodeState(),
        autoStartLoops: false
    )
    await keeper.awaitInitialization()
    await keeper.failLandForTesting(LandFailure(
        kind: .syncPlan,
        detail: "failed before the input (#1105)",
        position: LandFailurePosition(stage: .syncPhase)
    ))
    try #require(keeper.failure != nil, "the land failed")
    return keeper
}

private let p1 = PlayerID("p1")
private let c1 = ClientID("c1")
private let s1 = SessionID("s1")

@Suite("A closed land refuses before decoding the payload (#1105)", .timeLimit(.minutes(1)))
struct ClosedLandBeforeDecodeTests {
    @Test("an action whose payload doesn't decode, on a failed land, gets landClosed", arguments: [true, false])
    func actionGetsLandClosed(tick: Bool) async throws {
        let keeper = try await failedKeeper(tick: tick)
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: ClosedBeforeDecodeAction.self),
            payload: AnyCodable(WrongTypedAmount(amount: "not a number"))
        )
        await #expect(throws: LandInputRejection.landClosed) {
            _ = try await keeper.handleActionEnvelope(envelope, playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
    }

    @Test("a client event whose payload doesn't decode, on a failed land, gets landClosed", arguments: [true, false])
    func clientEventGetsLandClosed(tick: Bool) async throws {
        let keeper = try await failedKeeper(tick: tick)
        let type = AnyClientEvent(ClosedBeforeDecodeEvent(amount: 1)).type
        let event = AnyClientEvent(type: type, payload: AnyCodable(WrongTypedAmount(amount: "not a number")))
        await #expect(throws: LandInputRejection.landClosed) {
            try await keeper.handleClientEvent(event, playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
    }
}
