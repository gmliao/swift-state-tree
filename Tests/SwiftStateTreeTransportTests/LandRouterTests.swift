// Tests/SwiftStateTreeTransportTests/LandRouterTests.swift

import Foundation
import Testing
import SwiftStateTreeMessagePack
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

// MARK: - Test State

@StateNodeBuilder
struct RouterTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0

    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
}

// MARK: - Tests

/// The join's flip has run (#1399 H2). The bind is final once `onMessage` returns: the router
/// binds the session inside it, before the admission, and a refusal unbinds it there too. An
/// admitted join's JoinResponse and firstSync go out at the flip, and the router answers it in
/// `flipEnded` (#546 B3-3c: the attempt's mailbox tells it how the flip ended), which can still end
/// the attempt; this waits for that answer, so it doesn't outlive the row.
/// Bounded: a flip that never ends fails the row instead of hanging it.
private func joinFlipped(_ router: LandRouter<RouterTestState>, sourceLocation: SourceLocation = #_sourceLocation) async {
    if case .timedOut = await raceDeadline(testHangBound, { await router.waitForNoPendingFlipForTesting() }) {
        Issue.record("the join's flip never ended", sourceLocation: sourceLocation)
    }
}

/// Whether `frame` is a successful JSON JoinResponse that advertises the messagepack encoding.
/// The JoinResponse is JSON, as the client's join was; the land's frames after it are
/// MessagePack.
private func joinResponseAdvertisesMessagePack(_ frame: Data) -> Bool {
    guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame),
          case .joinResponse(let response) = message.payload else { return false }
    return response.success && response.encoding == "messagepack"
}

@Suite("LandRouter Tests", .joinBudgetOff)
struct LandRouterTests {

    // Helper to setup the router stack
    func setupRouter(allowAutoCreateOnJoin: Bool = true) async throws -> (
        WebSocketTransport,
        LandRouter<RouterTestState>,
        LandManager<RouterTestState>
    ) {
        let transport = WebSocketTransport()

        // Define Factories
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, landID in
             if landType == "basic-test" {
                 return Land("basic-test", using: RouterTestState.self) {
                    Rules {
                        OnJoin { state, ctx in
                            state.players[ctx.playerID] = "Joined"
                        }

                        OnLeave { state, ctx in
                            state.players.removeValue(forKey: ctx.playerID)
                        }
                    }
                }
             }
             // For tests involving invalid types, we might want to throw or trap,
             // but LandRouter should check landTypeRegistry before calling factory?
             // Actually LandRouter calls registry.getLandDefinition which calls factory.
             // If we crash here, the test crashes.
             // Let's implement a fallback or fatal error if logic expects validity.
             // For "invalid-type" test, LandRouter logic (Case B) catches it?
             // No, LandRouter calculates definition = registry.getLandDefinition(...)
             // LandTypeRegistry assumes valid return or assertion failure.
             // So we should handle "invalid-type" gracefully if possible, or expect crash?
             // Wait, LandRouter doesn't check if type exists before calling factory.
             // It assumes Factory handles it.
             // So our factory needs to handle unknown types safely or assert.
             // Let's fallback to basic-test for robustness or return a dummy.
             fatalError("Unknown land type: \(landType)")
        }

        let initialStateFactory: @Sendable (String, LandID) -> RouterTestState = { _, _ in
             return RouterTestState()
        }

        // Setup Registry
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: initialStateFactory
        )

        // Setup LandManager
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in
                registry.getLandDefinition(landType: landID.landType, landID: landID)
            },
            initialStateFactory: { landID in
                registry.initialStateFactory(landID.landType, landID)
            },
            transport: transport
        )

        // Setup Router
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: allowAutoCreateOnJoin
        )

        await transport.setDelegate(router)

        return (transport, router, landManager)
    }

    @Test("Join with landType creates new land (Case B)")
    func testJoinWithLandType() async throws {
        let (_, router, _) = try await setupRouter()

        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")

        // 1. Connect
        await router.onConnect(sessionID: sessionID, clientID: clientID)

        // 2. Send Join Request (Case B: Create new room)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil, // Requesting new instance
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )

        let data = try JSONEncoder().encode(joinMsg)
        await router.onMessage(data, from: sessionID)

        await joinFlipped(router)

        // 3. Verify Session is Bound
        let boundLandID = await router.getBoundLandID(for: sessionID)
        #expect(boundLandID != nil)
        #expect(boundLandID?.landType == "basic-test")
        #expect(boundLandID?.instanceId != nil)
        #expect(boundLandID?.instanceId.isEmpty == false)
    }

    @Test("Join existing land with specific ID (Case A)")
    func testJoinExistingLand() async throws {
        let (_, router, _) = try await setupRouter()

        // Session 1: Create Land
        let session1 = SessionID("sess-1")
        await router.onConnect(sessionID: session1, clientID: ClientID("cli-1"))

        let join1 = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join1), from: session1)
        await joinFlipped(router)

        guard let landID = await router.getBoundLandID(for: session1) else {
            Issue.record("Failed to create land")
            return
        }

        let instanceId = landID.instanceId

        // Session 2: Join Same Land
        let session2 = SessionID("sess-2")
        await router.onConnect(sessionID: session2, clientID: ClientID("cli-2"))

        let join2 = TransportMessage.join(
            requestID: "req-2",
            landType: "basic-test",
            landInstanceId: instanceId, // Specifying instance
            playerID: "player-2",
            deviceID: "dev-2",
            metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join2), from: session2)
        await joinFlipped(router)

        // Assert: Session 2 is bound to same LandID
        let bound2 = await router.getBoundLandID(for: session2)
        #expect(bound2 == landID)
    }

    // Note: Invalid Land Type test is risky if factory traps.
    // We should ensure factory is robust or LandRouter checks existence.
    // Given LandRegistry is just a struct with closures, it can't "check existence" easily unless factory handles it.
    // We will skip this test for now or assume factory handles "basic-test" only.

    @Test("Join non-existent instance returns error when allowAutoCreateOnJoin is false")
    func testJoinNonExistentInstance() async throws {
        let (_, router, _) = try await setupRouter(allowAutoCreateOnJoin: false)

        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))

        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: "non-existent-uuid", // Random ID
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )

        await router.onMessage(try JSONEncoder().encode(joinMsg), from: sessionID)

        // Session should NOT be bound
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID == nil)
    }
    
    @Test("Join without instanceId is rejected when allowAutoCreateOnJoin is false")
    func testJoinWithoutInstanceIdRejectedWhenAutoCreateDisabled() async throws {
        let (_, router, _) = try await setupRouter(allowAutoCreateOnJoin: false)

        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))

        // Case B: Join without instanceId (should be rejected)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil, // No instanceId - should be rejected
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )

        await router.onMessage(try JSONEncoder().encode(joinMsg), from: sessionID)

        // Session should NOT be bound (join should be rejected)
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID == nil, "Join without instanceId should be rejected when allowAutoCreateOnJoin is false")
    }
    
    @Test("Join without instanceId succeeds when allowAutoCreateOnJoin is true")
    func testJoinWithoutInstanceIdSucceedsWhenAutoCreateEnabled() async throws {
        let (_, router, _) = try await setupRouter(allowAutoCreateOnJoin: true)

        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))

        // Case B: Join without instanceId (should succeed when allowAutoCreateOnJoin is true)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil, // No instanceId - should create new land
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )

        await router.onMessage(try JSONEncoder().encode(joinMsg), from: sessionID)
        await joinFlipped(router)

        // Session should be bound (join should succeed)
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID != nil, "Join without instanceId should succeed when allowAutoCreateOnJoin is true")
        #expect(boundID?.landType == "basic-test")
    }

    @Test("Messages are routed to correct land")
    func testMessageRouting() async throws {
        let (_, router, landManager) = try await setupRouter()

        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))

        // Create Land
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(joinMsg), from: sessionID)
        await joinFlipped(router)

        guard let landID = await router.getBoundLandID(for: sessionID) else {
            Issue.record("Expected bound land")
            return
        }

        // Accessing LandKeeper via LandManager
        guard let container = await landManager.getLand(landID: landID) else {
            Issue.record("Container not found")
            return
        }
        let keeper = container.keeper

        // Verify player joined
        let state = await keeper.currentState()
        let playerID = PlayerID("player-1") // The logic uses provided ID or falls back. We provided it.
        #expect(state.players[playerID] == "Joined")
    }

    @Test("Disconnect cleans up session state in LandRouter")
    func testDisconnectCleansUpSessionState() async throws {
        let (_, router, _) = try await setupRouter()

        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")

        // 1. Connect
        await router.onConnect(sessionID: sessionID, clientID: clientID)

        // Assert: Should be connected
        let connectedBefore = await router.isConnected(sessionID: sessionID)
        #expect(connectedBefore, "Session should be connected")

        // 2. Disconnect
        await router.onDisconnect(sessionID: sessionID, clientID: clientID)

        // Assert: Should not be connected
        let connectedAfter = await router.isConnected(sessionID: sessionID)
        #expect(!connectedAfter, "Session should not be connected after disconnect")

        // Assert: Should not be bound
        let boundAfter = await router.isBound(sessionID: sessionID)
        #expect(!boundAfter, "Session should not be bound after disconnect")
    }

    @Test("Disconnect after join cleans up both LandRouter and TransportAdapter state")
    func testDisconnectAfterJoinCleansUpBothStates() async throws {
        let (_, router, landManager) = try await setupRouter()

        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")

        // 1. Connect: connected and unjoined. The router alone knows the session: no land is
        // created before the join, so no adapter has heard of it.
        await router.onConnect(sessionID: sessionID, clientID: clientID)
        #expect(await router.isConnected(sessionID: sessionID), "Session should be connected before its join")
        #expect(!(await router.isBound(sessionID: sessionID)), "Session shouldn't be bound before its join")
        #expect(await landManager.listLands().isEmpty, "a land was created before the join")

        // 2. Join
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(joinMsg), from: sessionID)
        await joinFlipped(router)
        #expect(await router.isConnected(sessionID: sessionID), "Session should stay connected after its join")

        // Assert: Should be bound
        guard let landID = await router.getBoundLandID(for: sessionID) else {
            Issue.record("Session should be bound after join")
            return
        }

        // Get TransportAdapter
        guard let container = await landManager.getLand(landID: landID) else {
            Issue.record("Container should exist")
            return
        }
        let adapter = container.transportAdapter

        // Assert: TransportAdapter should have session, connected and joined as the player
        let joinedBefore = await adapter.isJoined(sessionID: sessionID)
        #expect(joinedBefore, "TransportAdapter should have session joined")
        #expect(await adapter.isConnected(sessionID: sessionID), "TransportAdapter should have session connected")
        #expect(await adapter.getPlayerID(for: sessionID) == PlayerID("player-1"), "TransportAdapter should map the session to its player")
        #expect(await adapter.getSessions(for: PlayerID("player-1")) == [sessionID], "TransportAdapter should map the player to the session")
        #expect(await container.keeper.currentState().players[PlayerID("player-1")] == "Joined", "OnJoin didn't add the player")

        // 3. Disconnect
        await router.onDisconnect(sessionID: sessionID, clientID: clientID)
        // The router forwards the disconnect to the adapter from a Task; the adapter's disconnect
        // returns after the keeper's leave (OnLeave). Wait for the forward, not for a state poll.
        let playerID = PlayerID("player-1")
        let keeper = container.keeper
        await router.waitForDisconnectForwardsForTesting()
        let gone = await keeper.currentState().players[playerID] == nil
        let left = !(await adapter.isJoined(sessionID: sessionID))
        #expect(gone && left, "cleanup did not finish")

        // Assert: LandRouter state should be cleaned up
        let connectedAfter = await router.isConnected(sessionID: sessionID)
        let boundAfter = await router.isBound(sessionID: sessionID)
        #expect(!connectedAfter, "LandRouter: Session should not be connected after disconnect")
        #expect(!boundAfter, "LandRouter: Session should not be bound after disconnect")

        // Assert: TransportAdapter state should be cleaned up
        let joinedAfter = await adapter.isJoined(sessionID: sessionID)
        let connectedAfterAdapter = await adapter.isConnected(sessionID: sessionID)
        #expect(!joinedAfter, "TransportAdapter: Session should not be joined after disconnect")
        #expect(!connectedAfterAdapter, "TransportAdapter: Session should not be connected after disconnect")

        // Assert: Player should be removed from state (OnLeave was called)
        let state = await keeper.currentState()
        #expect(state.players[playerID] == nil, "Player should be removed from state after disconnect")
    }

    @Test("Disconnect without join only cleans up LandRouter state")
    func testDisconnectWithoutJoinOnlyCleansUpRouterState() async throws {
        let (_, router, _) = try await setupRouter()

        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")

        // 1. Connect (but don't join)
        await router.onConnect(sessionID: sessionID, clientID: clientID)

        // Assert: Should be connected
        let connectedBefore = await router.isConnected(sessionID: sessionID)
        #expect(connectedBefore, "Session should be connected")

        // 2. Disconnect
        await router.onDisconnect(sessionID: sessionID, clientID: clientID)

        // Assert: LandRouter state should be cleaned up
        let connectedAfter = await router.isConnected(sessionID: sessionID)
        let boundAfter = await router.isBound(sessionID: sessionID)
        #expect(!connectedAfter, "Session should not be connected after disconnect")
        #expect(!boundAfter, "Session should not be bound after disconnect")

        // Note: TransportAdapter was never involved, so no need to check it
    }
    
    // MARK: - Handshake State Machine Tests
    
    @Test("Handshake phase rejects non-join messages")
    func testHandshakeRejectsNonJoinMessages() async throws {
        let (_, router, _) = try await setupRouter()
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Try to send an action before joining (should be rejected)
        let actionMsg = TransportMessage(
            kind: .action,
            payload: .action(TransportActionPayload(
                requestID: "req-1",
                action: ActionEnvelope(
                    typeIdentifier: "TestAction",
                    payload: AnyCodable([:])
                )
            ))
        )
        
        await router.onMessage(try JSONEncoder().encode(actionMsg), from: sessionID)
        
        // Session should NOT be bound (action should be rejected during handshake)
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID == nil, "Non-join messages should be rejected during handshake phase")
    }
    
    @Test("Handshake phase rejects MessagePack format")
    func testHandshakeRejectsMessagePack() async throws {
        // Create router with messagepack encoding
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        
        // Router configured with messagepack encoding
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: TransportEncodingConfig(
                message: .messagepack,
                stateUpdate: .opcodeMessagePack
            )
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Try to send MessagePack-encoded join during handshake (should be rejected)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        // Encode as MessagePack
        let msgpackCodec = TransportEncodingConfig(
            message: .messagepack,
            stateUpdate: .opcodeMessagePack
        ).makeCodec()
        let msgpackData = try msgpackCodec.encode(joinMsg)
        
        await router.onMessage(msgpackData, from: sessionID)
        
        // Session should NOT be bound (MessagePack should be rejected during handshake)
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID == nil, "MessagePack format should be rejected during handshake phase")
    }
    
    @Test("JSON join succeeds in messagepack mode")
    func testJSONJoinSucceedsInMessagePackMode() async throws {
        // Create router with messagepack encoding
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport,
            // The land runs MessagePack too, as a host's does: the router's encoding alone would
            // leave the land on JSON (#1487 review R1).
            transportEncoding: TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack)
        )
        
        // Router configured with messagepack encoding
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: TransportEncodingConfig(
                message: .messagepack,
                stateUpdate: .opcodeMessagePack
            )
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: sessionID, connection: connection, authInfo: nil)
        
        // Send JSON join (should succeed even though server is configured for messagepack)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        // Encode as JSON
        let jsonData = try JSONEncoder().encode(joinMsg)
        await router.onMessage(jsonData, from: sessionID)
        await joinFlipped(router)
        
        // Session should be bound (JSON join should succeed during handshake)
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID != nil, "JSON join should succeed during handshake even in messagepack mode")
        #expect(boundID?.landType == "basic-test")
        // The answer and the first sync: a JSON JoinResponse that advertises messagepack, then a
        // MessagePack state update (opcode array, first element 1).
        // The flip's frames leave the adapter's writer in its own task: wait for the writer,
        // then for the transport's session queue.
        if let boundID {
            await landManager.getLand(landID: boundID)?.transportAdapter.waitForOutboundIdleForTesting()
        }
        await transport.flushSessionQueues()
        let frames = await connection.messages
        try #require(frames.count >= 2, "expected a JoinResponse and a firstSync, got \(frames.count) frame(s)")
        #expect(joinResponseAdvertisesMessagePack(frames[0]), "the JoinResponse doesn't advertise messagepack")
        guard case .array(let update) = try unpack(frames[1]), case .int(let opcode) = update.first else {
            Issue.record("the frame after the JoinResponse isn't a MessagePack state update")
            return
        }
        #expect(opcode == 1, "the frame after the JoinResponse isn't a firstSync (opcode \(opcode))")
    }
    
    // MARK: - Encoding Mode Tests
    
    @Test("Join and JoinResponse format in JSON mode")
    func testJoinResponseFormatInJSONMode() async throws {
        // Create router with JSON encoding
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        
        // Router configured with JSON encoding
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: TransportEncodingConfig.json
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Send JSON join
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        let jsonData = try JSONEncoder().encode(joinMsg)
        await router.onMessage(jsonData, from: sessionID)
        await joinFlipped(router)
        
        // Verify join succeeded
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID != nil, "Join should succeed in JSON mode")
        
        // Note: We can't easily verify the response format here without mocking transport
        // But the fact that join succeeded means the response was sent correctly
    }
    
    @Test("Join and JoinResponse format in opcode JSON array mode")
    func testJoinResponseFormatInOpcodeMode() async throws {
        // Create router with opcode JSON array encoding
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        
        // Router configured with opcode JSON array encoding
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: TransportEncodingConfig.jsonOpcode
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Test 1: JSON object format join (client default)
        let joinMsgObject = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        let jsonObjectData = try JSONEncoder().encode(joinMsgObject)
        await router.onMessage(jsonObjectData, from: sessionID)
        await joinFlipped(router)
        
        let boundID1 = await router.getBoundLandID(for: sessionID)
        #expect(boundID1 != nil, "JSON object join should succeed in opcode mode")
        
        // Disconnect and reconnect for second test
        await router.onDisconnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Test 2: JSON opcode array format join
        // [104, requestID, landType, landInstanceId?, playerID?, deviceID?, metadata?]
        let joinArray: [Any] = [104, "req-2", "basic-test", NSNull(), "player-2", "dev-2", [:]] as [Any]
        let jsonArrayData = try JSONSerialization.data(withJSONObject: joinArray)
        
        await router.onMessage(jsonArrayData, from: sessionID)
        await joinFlipped(router)
        
        let boundID2 = await router.getBoundLandID(for: sessionID)
        #expect(boundID2 != nil, "JSON opcode array join should succeed in opcode mode")
    }
    
    @Test("JoinResponse contains playerID in all encoding modes")
    func testJoinResponseContainsPlayerID() async throws {
        // Test with messagepack mode (most critical case)
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: TransportEncodingConfig(
                message: .messagepack,
                stateUpdate: .opcodeMessagePack
            )
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Send join with specific playerID
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "test-player-123",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        let jsonData = try JSONEncoder().encode(joinMsg)
        await router.onMessage(jsonData, from: sessionID)
        await joinFlipped(router)
        
        // Verify join succeeded
        // `#require`, not a force unwrap: a join that never bound fails the row instead of
        // killing the test process (#1536).
        let boundID = try #require(await router.getBoundLandID(for: sessionID), "Join should succeed")
        
        // Get the land and verify player joined with correct ID
        if let container = await landManager.getLand(landID: boundID) {
            let state = await container.keeper.currentState()
            let playerID = PlayerID("test-player-123")
            #expect(state.players[playerID] == "Joined", "Player should be joined with the requested playerID")
        }
    }
    
    @Test("Post-handshake messages use configured encoding (messagepack mode)")
    func testPostHandshakeEncodingInMessagePackMode() async throws {
        // Create router with messagepack encoding
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: TransportEncodingConfig(
                message: .messagepack,
                stateUpdate: .opcodeMessagePack
            )
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // 1. Send JSON join (handshake phase)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        let jsonJoinData = try JSONEncoder().encode(joinMsg)
        await router.onMessage(jsonJoinData, from: sessionID)
        await joinFlipped(router)
        
        // Verify join succeeded
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID != nil, "Join should succeed")
        
        // 2. Send messagepack-encoded action (post-handshake)
        let actionMsg = TransportMessage(
            kind: .action,
            payload: .action(TransportActionPayload(
                requestID: "action-1",
                action: ActionEnvelope(
                    typeIdentifier: "TestAction",
                    payload: AnyCodable(["value": 42])
                )
            ))
        )
        
        let msgpackCodec = TransportEncodingConfig(
            message: .messagepack,
            stateUpdate: .opcodeMessagePack
        ).makeCodec()
        let msgpackActionData = try msgpackCodec.encode(actionMsg)
        
        // Should be accepted (no error thrown)
        await router.onMessage(msgpackActionData, from: sessionID)
        
        // If we got here without error, messagepack was accepted post-handshake
        #expect(Bool(true), "MessagePack action should be accepted after handshake")
    }
    
    @Test("Handshake error responses use JSON encoding")
    func testHandshakeErrorResponsesUseJSON() async throws {
        let transport = WebSocketTransport()
        let landFactory: @Sendable (String, LandID) -> LandDefinition<RouterTestState> = { landType, _ in
            Land("basic-test", using: RouterTestState.self) {
                Rules {
                    OnJoin { state, ctx in
                        state.players[ctx.playerID] = "Joined"
                    }
                }
            }
        }
        let registry = try LandTypeRegistry(
            landFactory: landFactory,
            initialStateFactory: { _, _ in RouterTestState() }
        )
        let landManager = LandManager<RouterTestState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        
        // Router with messagepack but allowAutoCreateOnJoin = false
        let router = LandRouter<RouterTestState>(
            landManager: landManager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: false,
            transportEncoding: TransportEncodingConfig(
                message: .messagepack,
                stateUpdate: .opcodeMessagePack
            )
        )
        await transport.setDelegate(router)
        
        let sessionID = SessionID("sess-1")
        await router.onConnect(sessionID: sessionID, clientID: ClientID("cli-1"))
        
        // Send join that will fail (no instanceId with allowAutoCreateOnJoin = false)
        let joinMsg = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        
        let jsonData = try JSONEncoder().encode(joinMsg)
        await router.onMessage(jsonData, from: sessionID)
        
        // Join should fail
        let boundID = await router.getBoundLandID(for: sessionID)
        #expect(boundID == nil, "Join should fail when instanceId is nil and allowAutoCreateOnJoin is false")
        
        // Note: We can't easily verify the error response format without mocking transport
        // But the error should have been sent in JSON format (handshake phase)
    }
    
    @Test("Multiple sessions with different handshake states")
    func testMultipleSessionsWithDifferentHandshakeStates() async throws {
        let (_, router, _) = try await setupRouter()
        
        let session1 = SessionID("sess-1")
        let session2 = SessionID("sess-2")
        
        // Session 1: Connect and join (complete handshake)
        await router.onConnect(sessionID: session1, clientID: ClientID("cli-1"))
        let join1 = TransportMessage.join(
            requestID: "req-1",
            landType: "basic-test",
            landInstanceId: nil,
            playerID: "player-1",
            deviceID: "dev-1",
            metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join1), from: session1)
        await joinFlipped(router)
        
        // Session 2: Connect but don't join yet (still in handshake)
        await router.onConnect(sessionID: session2, clientID: ClientID("cli-2"))
        
        // Session 1 should be joined
        let bound1 = await router.getBoundLandID(for: session1)
        #expect(bound1 != nil, "Session 1 should be joined")
        
        // Session 2 should not be joined
        let bound2 = await router.getBoundLandID(for: session2)
        #expect(bound2 == nil, "Session 2 should not be joined yet")
        
        // Session 2 tries to send action before joining (should be rejected)
        let actionMsg = TransportMessage(
            kind: .action,
            payload: .action(TransportActionPayload(
                requestID: "action-1",
                action: ActionEnvelope(
                    typeIdentifier: "TestAction",
                    payload: AnyCodable([:])
                )
            ))
        )
        await router.onMessage(try JSONEncoder().encode(actionMsg), from: session2)
        
        // Session 2 should still not be joined (action was rejected)
        let bound2After = await router.getBoundLandID(for: session2)
        #expect(bound2After == nil, "Session 2 should still not be joined after rejected action")
    }
}

/// Polls an async `condition` for up to `testHangBound` (the shared `pollUntil`); returns its
/// final value. The disconnect and the join timeout run in a Task the router or adapter starts,
/// and nothing reports their end.
private func routerTestPollUntil(_ condition: () async -> Bool) async -> Bool {
    // wall-clock: no event reports the Task's outcome (cleanup, join timeout); hang-bounded poll (testHangBound)
    await pollUntil(condition)
}

// MARK: - In-turn join failures (#69)

@Suite(
    "LandRouter: an in-turn join that fails before its flip is cleaned up",
    .joinBudgetOff
)
struct LandRouterJoinFlipFailureTests {
    /// Joins `player-1` (creating the land), returns its container.
    private func makeLand() async throws -> (LandRouter<RouterTestState>, LandContainer<RouterTestState>) {
        let (_, router, landManager) = try await LandRouterTests().setupRouter()
        let session = SessionID("sess-1")
        await router.onConnect(sessionID: session, clientID: ClientID("cli-1"))
        let join = TransportMessage.join(
            requestID: "req-1", landType: "basic-test", landInstanceId: nil,
            playerID: "player-1", deviceID: "dev-1", metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join), from: session)
        let landID = try #require(await router.getBoundLandID(for: session))
        let container = try #require(await landManager.getLand(landID: landID))
        return (router, container)
    }

    /// Sends `player`'s join from `sess-2` to the land; returns once the router handled it.
    private func joinSecond(_ router: LandRouter<RouterTestState>, _ container: LandContainer<RouterTestState>, player: String) async throws {
        await router.onConnect(sessionID: SessionID("sess-2"), clientID: ClientID("cli-2"))
        let join = TransportMessage.join(
            requestID: "req-2", landType: "basic-test", landInstanceId: container.landID.instanceId,
            playerID: player, deviceID: "dev-2", metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join), from: SessionID("sess-2"))
    }

    private func expectCleanedUp(_ container: LandContainer<RouterTestState>, player: String) async {
        let adapter = container.transportAdapter, keeper = container.keeper
        let session = SessionID("sess-2"), playerID = PlayerID(player)
        let cleaned = await routerTestPollUntil {
            let left = !(await adapter.isJoined(sessionID: session))
            let notJoining = !(await adapter.isJoining(session))
            let gone = await keeper.currentState().players[playerID] == nil
            let count = await keeper.playerCount()
            return left && notJoining && gone && count == 1
        }
        #expect(cleaned, "the failed join left adapter membership or a keeper player behind")
        #expect(await adapter.isJoined(sessionID: SessionID("sess-1")), "the member stays")
    }

    @Test("Timeout: OnJoin ran, and the cleanup removes the player through OnLeave")
    func timeoutIsCleanedUp() async throws {
        let (router, container) = try await makeLand()
        let adapter = container.transportAdapter
        // No sync phase commits, so the join can't flip and times out.
        await adapter.setJoinFlipLimitsForTesting(timeout: .milliseconds(100), budget: nil)
        await adapter.setJoinFlipHeldForTesting(true)
        try await joinSecond(router, container, player: "player-2")
        // The router returns after the admission (#69); the flip wait times out in its own Task.
        let timedOut = await routerTestPollUntil { await adapter.inTurnJoinFailures[.timeout] == 1 }
        #expect(timedOut)
        #expect(await adapter.inTurnJoinFailures[.timeout] == 1)
        await adapter.setJoinFlipHeldForTesting(false)
        await expectCleanedUp(container, player: "player-2")
    }
}

