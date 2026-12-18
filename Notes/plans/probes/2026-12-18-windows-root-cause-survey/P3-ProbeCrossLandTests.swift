// Survey probe P3 (Notes/plans/2026-12-18-windows-root-cause-survey.md, M3c): not for merge.
// One WebSocketTransport serves one router over two instances of one land type. Does the public
// `Transport.send(_:to:)` with `.player`/`.broadcast` reach a session bound to the other land?
import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct ProbeCrossState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [String] = []
}

private actor ProbeConnection: WebSocketConnection {
    private(set) var frames: [Data] = []
    private var waiters: [(Data, CheckedContinuation<Void, Never>)] = []
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        frames.append(data)
        for (marker, c) in waiters where marker == data { c.resume() }
        waiters.removeAll { $0.0 == data }
    }
    /// Returns once `marker` arrived (the per-session queue is FIFO, so every frame sent before it did too).
    func waitFor(_ marker: Data) async {
        if frames.contains(marker) { return }
        await withCheckedContinuation { waiters.append((marker, $0)) }
    }
    func close() async throws {}
    func close(with close: SessionClose) async throws {}
    func got(_ data: Data) -> Bool { frames.contains(data) }
}

private func probeLand() -> LandDefinition<ProbeCrossState> {
    Land("probe-cross", using: ProbeCrossState.self) {
        Rules {
            CanJoin { _, _, _ in .allow }
            OnJoin { state, ctx in state.players.append(ctx.playerID.rawValue) }
        }
    }
}

@Suite("Survey probe P3: public sends across lands on one transport", .joinBudgetOff, .timeLimit(.minutes(2)))
struct ProbeCrossLandTests {
    @Test("P3", arguments: ["same player in both lands", "different players"])
    func crossing(_ shape: String) async throws {
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(landFactory: { _, _ in probeLand() }, initialStateFactory: { _, _ in ProbeCrossState() })
        let manager = LandManager<ProbeCrossState>(landFactory: { _ in probeLand() }, initialStateFactory: { _ in ProbeCrossState() }, transport: transport)
        let router = LandRouter<ProbeCrossState>(landManager: manager, landTypeRegistry: registry, transport: transport, allowAutoCreateOnJoin: true)
        await transport.setDelegate(router)
        let landA = LandID(landType: "probe-cross", instanceId: "A")
        let landB = LandID(landType: "probe-cross", instanceId: "B")
        for land in [landA, landB] {
            _ = try await manager.getOrCreateLand(landID: land, definition: probeLand(), initialState: ProbeCrossState(), metadata: [:])
        }
        let players = shape == "same player in both lands" ? ["p", "p"] : ["p", "q"]
        var connections: [ProbeConnection] = []
        for (n, land) in [landA, landB].enumerated() {
            let session = SessionID("s\(land.instanceId)")
            let connection = ProbeConnection()
            await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
            let frame = try JSONEncoder().encode(TransportMessage.join(
                requestID: "join-\(n)", landType: "probe-cross", landInstanceId: land.instanceId,
                playerID: players[n], deviceID: nil, metadata: StateUpdateFeature.joinMetadata))
            await router.onMessage(frame, from: session)
            await router.waitForNoPendingFlipForTesting()
            #expect(await router.getBoundLandID(for: session) == land)
            connections.append(connection)
        }
        let toPlayer = Data("probe-player-p".utf8), toAll = Data("probe-broadcast".utf8)
        await transport.send(toPlayer, to: .player(PlayerID("p")))
        await transport.send(toAll, to: .broadcast)
        for (n, connection) in connections.enumerated() {
            let marker = Data("probe-marker-\(n)".utf8)
            await transport.send(marker, to: .session(SessionID("s\(n == 0 ? "A" : "B")")))
            await connection.waitFor(marker)
        }
        let a = (await connections[0].got(toPlayer), await connections[0].got(toAll))
        let b = (await connections[1].got(toPlayer), await connections[1].got(toAll))
        print("P3 RESULT [\(shape)] land A session (player \(players[0])): player-p=\(a.0) broadcast=\(a.1); land B session (player \(players[1])): player-p=\(b.0) broadcast=\(b.1)")
    }
}
