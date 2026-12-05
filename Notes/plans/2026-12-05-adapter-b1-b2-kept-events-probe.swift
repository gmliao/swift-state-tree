// Probe P7 of Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md (#546, #954 D10 (b)).
//
// Question: with the real adapter on a land without periodic sync (no `Tick`), can a committed
// phase leave events queued (`keepsEvents`, TA:3042-3044), so that every sync-only turn asks for
// the next one (`.keptEvents`, LK:7881-7882) without end? A fake port that always keeps does
// loop (`KeepsEventsTransport`, KeeperCorePathTests.swift:2238); this asks whether the real
// adapter ever does. Each case sends events out of phase, syncs once, then waits for the
// keeper's requested turns to settle within the hang bound and prints the `.keptEvents` count.
// A case that doesn't settle is the answer "unbounded" for that shape.
//
// Run: copy into Tests/SwiftStateTreeTransportTests/ on a throwaway probe branch, then
//   swift test --filter KeptEventsReArmProbe
// Not part of the repository's tests.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct KeptEventsProbeState: StateNodeProtocol {
    @Sync(.broadcast) var stamp: Int = 0
    init() {}
}

@Payload
struct KeptEventsProbeEvent: ServerEventPayload {
    let note: String
}

@Payload
struct KeptEventsProbeSetAction: ActionPayload {
    typealias Response = KeptEventsProbeSetResponse
    let stamp: Int
}

@Payload
struct KeptEventsProbeSetResponse: ResponsePayload {
    let ok: Bool
}

/// Tickless: no periodic sync, so a kept event is the keeper's only reason for another turn.
private func keptEventsProbeLand() -> LandDefinition<KeptEventsProbeState> {
    Land("kept-events-probe", using: KeptEventsProbeState.self) {
        ServerEvents { Register(KeptEventsProbeEvent.self) }
        Rules {
            HandleAction(KeptEventsProbeSetAction.self) { state, action, _ in
                state.stamp = action.stamp
                return KeptEventsProbeSetResponse(ok: true)
            }
        }
    }
}

enum KeptEventsProbeCase: String, CaseIterable, Sendable {
    /// A targeted event to the joined player.
    case toJoinedPlayer
    /// A broadcast event.
    case toAll
    /// A targeted event to a player that never joined.
    case toAbsentPlayer
    /// A targeted event to a session that connected and never joined.
    case toUnjoinedSession
    /// A targeted event and a state change in the same sync.
    case withStateChange
}

enum KeptEventsProbeEncoding: String, CaseIterable, Sendable {
    case json, opcode, messagepack

    var config: TransportEncodingConfig {
        switch self {
        case .json: .json
        case .opcode: .opcode
        case .messagepack: .messagepack
        }
    }
}

@Suite("Probe: kept events across commits on a land without periodic sync (#546 P7, #954 D10 b)", .timeLimit(.minutes(1)))
struct KeptEventsReArmProbe {
    @Test("A sync after out-of-phase events settles, and how many kept-events turns it asked for",
          arguments: KeptEventsProbeCase.allCases, KeptEventsProbeEncoding.allCases)
    func keptEventsSettle(_ shape: KeptEventsProbeCase, _ encoding: KeptEventsProbeEncoding) async throws {
        let transport = BlockingTransport()
        let keeper = LandKeeper<KeptEventsProbeState>(definition: keptEventsProbeLand(), initialState: KeptEventsProbeState())
        let adapter = TransportAdapter<KeptEventsProbeState>(
            keeper: keeper,
            transport: transport,
            landID: "kept-events-probe",
            transportEnvConfig: TransportEnvConfig(
                enableDirtyTracking: true,
                useSnapshotForSync: true,
                syncStrategy: .delta,
                profilingConfig: nil
            ),
            encodingConfig: encoding.config
        )
        await keeper.setTransport(adapter)
        await transport.setDelegate(adapter)
        let session = SessionID("kep-session")
        let client = ClientID("kep-client")
        let player = PlayerID("kep-player")
        await adapter.onConnect(sessionID: session, clientID: client)
        try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: session, clientID: client, playerID: player)
        await adapter.waitForOutboundIdleForTesting()

        let before = await keeper.requestedSyncTurnsForTesting[.keptEvents, default: 0]
        let event = AnyServerEvent(KeptEventsProbeEvent(note: shape.rawValue))
        switch shape {
        case .toJoinedPlayer:
            await adapter.sendEvent(event, to: .player(player))
        case .toAll:
            await adapter.sendEvent(event, to: .all)
        case .toAbsentPlayer:
            await adapter.sendEvent(event, to: .player(PlayerID("kep-absent")))
        case .toUnjoinedSession:
            let lurker = SessionID("kep-lurker")
            await adapter.onConnect(sessionID: lurker, clientID: ClientID("kep-lurker-client"))
            await adapter.sendEvent(event, to: .session(lurker))
        case .withStateChange:
            let envelope = ActionEnvelope(
                typeIdentifier: String(describing: KeptEventsProbeSetAction.self),
                payload: AnyCodable(KeptEventsProbeSetAction(stamp: 7))
            )
            _ = try await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
            await adapter.sendEvent(event, to: .player(player))
        }
        let outcome = await adapter.syncNowReportingOutcome()

        // Settles: the requested turns end and the adapter's background syncs too. An unbounded
        // kept-events chain never settles, and the hang bound reports it.
        let settled = await withinHangBound {
            await keeper.waitForRequestedSyncTurnsForTesting()
            await adapter.waitForBackgroundSyncsForTesting()
        }
        let kept = await keeper.requestedSyncTurnsForTesting[.keptEvents, default: 0] - before
        print("P7 \(shape.rawValue) \(encoding.rawValue): outcome=\(outcome) settled=\(settled) keptEventsTurns=\(kept)")
        #expect(settled, "\(shape.rawValue) \(encoding.rawValue): the kept-events chain doesn't settle")
        #expect(kept <= 1, "\(shape.rawValue) \(encoding.rawValue): \(kept) kept-events turns for one sync")
    }
}
