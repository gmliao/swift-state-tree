// Tests/SwiftStateTreeTransportTests/TransportAdapterCrossLandBroadcastTests.swift
//
// One `WebSocketTransport` serves every land instance of a land type (`NIOLandHost.register`
// creates one per type; `LandManager` creates one adapter per instance on it). An `.all` server
// event of one land must reach only that land's sessions. In json and opcodeJsonArray the event
// is sent immediately; `.all` used to map to the transport's `.broadcast`, which reaches every
// session on the shared transport, i.e. other lands' players too. Event frames carry no landID,
// so the client cannot tell them apart.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct CrossLandTestState: StateNodeProtocol {
    @Sync(.broadcast) var value: Int = 0
    init() {}
}

@Payload
struct CrossLandEvent: ServerEventPayload {
    let message: String
    init(message: String) {
        self.message = message
    }
}

private actor CrossLandConnection: WebSocketConnection {
    private var frames: [Data] = []
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        frames.append(data)
        let ready = frameWaiters.filter { data.range(of: Data($0.text.utf8)) != nil }
        frameWaiters.removeAll { waiter in ready.contains { $0.text == waiter.text } }
        for waiter in ready { waiter.continuation.resume() }
    }
    func close() async throws {}
    func recorded() -> [Data] { frames }

    private var frameWaiters: [(text: String, continuation: CheckedContinuation<Void, Never>)] = []

    /// Resumes once a frame containing `text` has arrived. Event-driven: no polling, no sleep.
    func frameArrival(containing text: String) async {
        if frames.contains(where: { $0.range(of: Data(text.utf8)) != nil }) { return }
        await withCheckedContinuation { continuation in
            frameWaiters.append((text, continuation))
        }
    }
}

private struct CrossLandRoom {
    let adapter: TransportAdapter
    let session: SessionID
    let connection: CrossLandConnection
}

private func makeRoom(
    _ name: String,
    transport: WebSocketTransport,
    encoding: TransportEncodingConfig,
    playerID: PlayerID? = nil
) async throws -> CrossLandRoom {
    let definition = Land("cross-land", using: CrossLandTestState.self) {
        ServerEvents { Register(CrossLandEvent.self) }
        Rules {}
    }
    let keeper = LandKeeper<CrossLandTestState>(definition: definition, initialState: CrossLandTestState())
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "cross-land:\(name)",
        encodingConfig: encoding,
        suppressMissingPathHashesWarning: true
    )
    let session = SessionID("cl-session-\(name)")
    let client = ClientID("cl-client-\(name)")
    let connection = CrossLandConnection()
    await transport.handleConnection(sessionID: session, connection: connection)
    await adapter.onConnect(sessionID: session, clientID: client)
    try await simulateRouterJoin(
        adapter: adapter,
        keeper: keeper,
        sessionID: session,
        clientID: client,
        playerID: playerID ?? PlayerID("cl-player-\(name)")
    )
    return CrossLandRoom(adapter: adapter, session: session, connection: connection)
}

private func count(_ marker: String, in frames: [Data]) -> Int {
    frames.filter { $0.range(of: Data(marker.utf8)) != nil }.count
}

private func encodingNamed(_ name: String) -> TransportEncodingConfig {
    switch name {
    case "json": .json
    case "opcodeJsonArray": .opcode
    default: .messagepack
    }
}

/// Returns once every frame the two adapters handed to the transport has reached its connection.
///
/// The adapters' writers pass frames to the transport asynchronously, so each adapter is awaited
/// idle first. Then a boundary marker goes straight through the transport to each session. A
/// session's queue is FIFO: when its marker has arrived, everything queued before it has too, so a
/// frame that is not there by then is not coming.
private func awaitBoundary(
    _ roomA: CrossLandRoom, _ roomB: CrossLandRoom, transport: WebSocketTransport, tag: String
) async {
    await roomA.adapter.waitForOutboundIdleForTesting()
    await roomB.adapter.waitForOutboundIdleForTesting()
    let boundary = "cross-land-boundary-\(tag)"
    await transport.send(Data(boundary.utf8), to: .session(roomA.session))
    await transport.send(Data(boundary.utf8), to: .session(roomB.session))
    await roomA.connection.frameArrival(containing: boundary)
    await roomB.connection.frameArrival(containing: boundary)
}

@Suite("Server events stay inside their land on a shared transport", .timeLimit(.minutes(1)))
struct TransportAdapterCrossLandBroadcastTests {

    @Test(
        "land A's .all event reaches land A's session only",
        arguments: ["json", "opcodeJsonArray", "opcodeMessagePack"]
    )
    func allEventDoesNotLeakToOtherLand(encodingName: String) async throws {
        let encoding = encodingNamed(encodingName)
        // No delegate: the test registers sessions with each adapter itself (the router's job).
        let transport = WebSocketTransport()
        let roomA = try await makeRoom("a-\(encodingName)", transport: transport, encoding: encoding)
        let roomB = try await makeRoom("b-\(encodingName)", transport: transport, encoding: encoding)

        let marker = "cross-land-event-\(encodingName)"
        await roomA.adapter.sendEvent(AnyServerEvent(CrossLandEvent(message: marker)), to: .all)
        // opcodeMessagePack queues events for the next sync cycle.
        await roomA.adapter.syncNow()
        await roomB.adapter.syncNow()

        await awaitBoundary(roomA, roomB, transport: transport, tag: encodingName)

        let aFrames = await roomA.connection.recorded()
        let bFrames = await roomB.connection.recorded()
        #expect(count(marker, in: aFrames) == 1, "land A's session gets its own event once")
        let leaked = bFrames.filter { $0.range(of: Data(marker.utf8)) != nil }
        #expect(
            leaked.isEmpty,
            "land B's session must not get land A's event; got \(leaked.map { String(decoding: $0, as: UTF8.self) })"
        )
    }

    @Test(
        "land A's .player event reaches land A's session only, when both lands have that player ID",
        arguments: ["json", "opcodeJsonArray", "opcodeMessagePack"]
    )
    func playerEventDoesNotLeakToOtherLand(encodingName: String) async throws {
        let encoding = encodingNamed(encodingName)
        let transport = WebSocketTransport()
        let shared = PlayerID("cl-player-shared-\(encodingName)")
        let roomA = try await makeRoom("pa-\(encodingName)", transport: transport, encoding: encoding, playerID: shared)
        let roomB = try await makeRoom("pb-\(encodingName)", transport: transport, encoding: encoding, playerID: shared)

        let marker = "cross-land-player-event-\(encodingName)"
        await roomA.adapter.sendEvent(AnyServerEvent(CrossLandEvent(message: marker)), to: .player(shared))
        await roomA.adapter.syncNow()
        await roomB.adapter.syncNow()
        await awaitBoundary(roomA, roomB, transport: transport, tag: encodingName)

        let aFrames = await roomA.connection.recorded()
        let bFrames = await roomB.connection.recorded()
        #expect(count(marker, in: aFrames) == 1, "land A's session gets its own event once")
        let leaked = bFrames.filter { $0.range(of: Data(marker.utf8)) != nil }
        #expect(
            leaked.isEmpty,
            "land B's session must not get land A's event; got \(leaked.map { String(decoding: $0, as: UTF8.self) })"
        )
    }
}
