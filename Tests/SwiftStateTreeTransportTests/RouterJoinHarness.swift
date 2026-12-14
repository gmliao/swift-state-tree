// Tests/SwiftStateTreeTransportTests/RouterJoinHarness.swift
//
// A router over a `WebSocketTransport` with one land, for the rows that joined through the
// adapter's own join frame (`enableLegacyJoin`, removed in #1333 PR C, D1 (a)). A client's join
// frame goes to the router, which joins the land's adapter in turn, as a hosted land does.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// A connection that records every frame it is sent and its closes.
actor RouterJoinConnection: WebSocketConnection {
    private(set) var frames: [Data] = []
    private(set) var closeCodes: [UInt16] = []
    /// The closes sent with a `SessionClose` (code, reason, grace).
    private(set) var sessionCloses: [SessionClose] = []
    private let sent = TestGate()
    private let closed = TestGate()
    private var onSend: (@Sendable (Data) async -> Void)?

    init() {
        sent.open()
        closed.open()
    }

    /// Runs `hook` after each frame is recorded, on the transport's send task.
    func setOnSend(_ hook: (@Sendable (Data) async -> Void)?) { onSend = hook }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        frames.append(data)
        await sent.arrive()
        if let onSend { await onSend(data) }
    }

    func close() async throws {
        closeCodes.append(1000)
        await closed.arrive()
    }

    func close(with close: SessionClose) async throws {
        closeCodes.append(close.code)
        sessionCloses.append(close)
        await closed.arrive()
    }

    /// Waits for the connection's first close; `false` at the hang bound.
    func waitUntilClosed() async -> Bool {
        await closed.waitForArrivals(1)
    }

    /// The frames sent so far, decoded as JSON transport messages (the others are skipped).
    var messages: [TransportMessage] {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
    }

    /// The error codes among the messages sent so far.
    var errorCodes: [String] {
        messages.compactMap { if case .error(let payload) = $0.payload { return payload.code } else { return nil } }
    }

    /// Waits until `count` frames have been sent in all; `false` at the hang bound.
    func waitForFrames(_ count: Int) async -> Bool {
        await sent.waitForArrivals(count)
    }
}

/// The client ID the next connection gets (`connect(_:clientID:)`); the transport numbers the
/// rest.
final class NextClientID: @unchecked Sendable {
    private let lock = NSLock()
    private var next: ClientID?
    func set(_ id: ClientID?) { lock.withLock { next = id } }
    func take(_ generation: UInt64) -> ClientID {
        lock.withLock {
            defer { next = nil }
            return next ?? ClientID("c\(generation)")
        }
    }
}

/// A router, its transport and one land (`definition.id`, instance `instance`), created up front
/// so a row can reach its adapter and keeper before any join.
struct RouterJoinHarness<State: StateNodeProtocol> {
    let transport: WebSocketTransport
    let router: LandRouter<State>
    let container: LandContainer<State>
    let landType: String
    let instance: String
    let nextClientID: NextClientID

    var adapter: TransportAdapter { container.transportAdapter }
    var keeper: LandKeeper<State> { container.keeper }

    static func make(
        _ definition: LandDefinition<State>,
        initialState: @escaping @Sendable () -> State,
        instance: String = "one",
        createGuestSession: (@Sendable (SessionID, ClientID) -> PlayerSession)? = nil,
        authenticatesPlayers: Bool = false,
        transportEncoding: TransportEncodingConfig = .json
    ) async throws -> RouterJoinHarness {
        let transport = WebSocketTransport()
        let nextClientID = NextClientID()
        await transport.setClientIDSupplierForTesting { nextClientID.take($0) }
        let registry = try LandTypeRegistry<State>(
            landFactory: { _, _ in definition },
            initialStateFactory: { _, _ in initialState() }
        )
        let manager = LandManager<State>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in initialState() },
            transport: transport,
            createGuestSession: createGuestSession,
            authenticatesPlayers: authenticatesPlayers,
            transportEncoding: transportEncoding
        )
        let router = LandRouter<State>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            createGuestSession: createGuestSession,
            authenticatesPlayers: authenticatesPlayers,
            transportEncoding: transportEncoding
        )
        await transport.setDelegate(router)
        let landID = LandID(landType: definition.id, instanceId: instance)
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: initialState(), metadata: [:])
        return RouterJoinHarness(transport: transport, router: router, container: container, landType: definition.id, instance: instance, nextClientID: nextClientID)
    }

    /// Connects `session` through the transport, as a client's socket does, with `clientID` when
    /// one is given.
    @discardableResult
    func connect(_ session: SessionID, clientID: ClientID? = nil, authInfo: AuthenticatedInfo? = nil) async -> RouterJoinConnection {
        let connection = RouterJoinConnection()
        nextClientID.set(clientID)
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: authInfo)
        return connection
    }

    /// Ends `session`'s connection through the transport, as a closed socket does, and waits
    /// for the router's forward of it to the land's adapter (the forward runs in a Task).
    func disconnect(_ session: SessionID) async {
        await transport.handleDisconnection(sessionID: session)
        await router.waitForDisconnectForwardsForTesting()
    }

    /// Sends a client frame from `session` to the router. A JSON join frame is addressed to this
    /// harness's land first (its land type and instance), keeping its request ID, player ID,
    /// device ID and metadata: the rows' join frames named a land the adapter didn't check.
    func send(_ frame: Data, from session: SessionID) async {
        if let message = try? JSONDecoder().decode(TransportMessage.self, from: frame),
           case .join(let join) = message.payload,
           let addressed = try? JSONEncoder().encode(TransportMessage.join(
               requestID: join.requestID, landType: landType, landInstanceId: instance,
               playerID: join.playerID, deviceID: join.deviceID, metadata: join.metadata
           )) {
            await router.onMessage(addressed, from: session)
            return
        }
        await router.onMessage(frame, from: session)
    }

    /// The JSON join frame for this land.
    func joinFrame(
        _ requestID: String = "join-1",
        playerID: String? = nil,
        deviceID: String? = nil,
        metadata: [String: AnyCodable]? = nil
    ) throws -> Data {
        try JSONEncoder().encode(TransportMessage.join(
            requestID: requestID, landType: landType, landInstanceId: instance,
            playerID: playerID, deviceID: deviceID, metadata: metadata
        ))
    }

    /// Waits until every frame sent so far has reached its connection: the in-turn joins' flips
    /// (the router's handler returns after a join's admission, before its flip), then the
    /// adapter's writer, then the transport's per-session send queues. Call it before reading a
    /// connection's frames.
    func settle() async {
        await router.waitForNoPendingFlipForTesting()
        await adapter.waitForOutboundIdleForTesting()
        await transport.flushSessionQueues()
    }

    /// Sends `session`'s join frame to the router and returns when the router's handler does,
    /// after the join's admission (OnJoin applied, the session joined). Its JoinResponse and
    /// firstSync go out at the flip, after it: `settle()` waits for them.
    func join(
        _ session: SessionID,
        requestID: String = "join-1",
        playerID: String? = nil,
        deviceID: String? = nil,
        metadata: [String: AnyCodable]? = nil
    ) async throws {
        let frame = try joinFrame(requestID, playerID: playerID, deviceID: deviceID, metadata: metadata)
        await router.onMessage(frame, from: session)
    }
}
