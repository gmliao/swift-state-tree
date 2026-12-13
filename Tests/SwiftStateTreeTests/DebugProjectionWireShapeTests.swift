// Tests/SwiftStateTreeTests/DebugProjectionWireShapeTests.swift
//
// The debug projection must carry values in the same shape as the state wire, so a client's
// reconstructed state can be compared with it directly; fixed-point types stay raw integers (#79).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeDeterministicMath

@StateNodeBuilder
struct DebugProjectionWireShapeState: StateNodeProtocol {
    @Sync(.broadcast)
    var position: Position2 = Position2(x: 1.5, y: -0.25)

    public init() {}
}

private actor WireShapeRecordingTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var sent: [Data] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sent.append(message)
    }
}

/// The adapter's default config with both diff paths pinned: the typed sync tables with typed leaf
/// values (the default), and the snapshot diff (the fallback). Pinned, so every build job runs both
/// and no environment flag reaches this test (scripts/check-variant-test-selection.sh).
private func wireShapeConfig(tables: Bool) -> TransportEnvConfig {
    var config = TransportEnvConfig(
        enableDirtyTracking: true,
        useSnapshotForSync: true,
        syncStrategy: .delta,
        profilingConfig: nil
    )
    config.useSyncTables = tables
    config.typedLeafValues = tables
    return config
}

@Test("Debug projection carries Position2 in the state-wire shape (raw fixed-point integers), on the sync tables and on the snapshot diff", arguments: [true, false])
func debugProjectionUsesWireShapeForFixedPoint(tables: Bool) async throws {
    let definition = Land("debug-projection-wire-shape", using: DebugProjectionWireShapeState.self) {
        Rules {}
    }
    let keeper = LandKeeper<DebugProjectionWireShapeState>(
        definition: definition,
        initialState: DebugProjectionWireShapeState()
    )
    let transport = WireShapeRecordingTransport()
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "debug-projection-wire-shape",
        transportEnvConfig: wireShapeConfig(tables: tables)
    )
    // The cell runs the path it names.
    #expect(await adapter.usesSyncTablesForTesting() == tables)
    #expect(await adapter.usesTypedLeafValuesForTesting() == tables)
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)

    let session = SessionID("s1")
    let client = ClientID("c1")
    let player = PlayerID("p1")
    await adapter.onConnect(sessionID: session, clientID: client)
    // The adapter's in-turn join (#1333): the joiner's JoinResponse and firstSync go out at its flip.
    _ = try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
        playerSession: PlayerSession(playerID: player.rawValue),
        clientID: client,
        sessionID: session,
        authInfo: nil,
        joinResponse: testJoinResponseBuilder(landID: "debug-projection-wire-shape")
    )
    _ = try? await withinDeadline("the outbound writer drains") { await adapter.waitForOutboundIdleForTesting() }

    // The value the state wire carried for `position` in the joiner's firstSync.
    let decoder = JSONStateUpdateDecoder()
    let wirePatches: [StatePatch] = await transport.sent.compactMap { try? decoder.decode(data: $0).update }
        .flatMap { update -> [StatePatch] in
            switch update {
            case .firstSync(let patches), .diff(let patches): return patches
            case .noChange: return []
            }
        }
    let wireValue = wirePatches.first { $0.path == "/position" }.flatMap { patch -> SnapshotValue? in
        if case .set(let value) = patch.operation { return value }
        return nil
    }
    let wire = try #require(wireValue, "state wire did not carry /position")

    let freeze = try await adapter.debugFreeze()
    let projection = try await adapter.debugProjection(playerID: player)
    #expect(projection.state["position"] == wire)

    // Encoded DTO: fixed-point stays integer, nested as the wire nests it.
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(projection)) as? [String: Any]
    let position = (json?["state"] as? [String: Any])?["position"] as? [String: Any]
    let vector = position?["v"] as? [String: Any]
    #expect(vector?["x"] as? Int == 1500)
    #expect(vector?["y"] as? Int == -250)

    _ = await adapter.debugResume(freezeToken: freeze.freezeToken)
}
