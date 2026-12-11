// Tests/SwiftStateTreeTransportTests/TransportAdapterOpcodeDecodingTests.swift
//
// Tests for TransportAdapter decoding opcode array format messages from client

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@Payload
struct OpcodeDecodingTestAction: ActionPayload {
    typealias Response = OpcodeDecodingTestActionResponse
    
    let message: String
}

@Payload
struct OpcodeDecodingTestActionResponse: ResponsePayload {
    let success: Bool
}

@Payload
struct OpcodeDecodingTestIncrementEvent: ClientEventPayload {
    // Empty payload
}

@StateNodeBuilder
struct OpcodeDecodingTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0
    
    @Sync(.broadcast)
    var lastAction: String? = nil
}

@Suite("TransportAdapter Opcode Decoding Tests")
struct TransportAdapterOpcodeDecodingTests {
    
    @Test("TransportAdapter decodes opcode array format action from client")
    func testDecodeOpcodeArrayAction() async throws {
        let definition = Land(
            "opcode-test",
            using: OpcodeDecodingTestState.self
        ) {
            Rules {
                HandleAction(OpcodeDecodingTestAction.self) { state, action, _ in
                    state.lastAction = action.message
                    return OpcodeDecodingTestActionResponse(success: true)
                }
            }
        }
        
        // The harness's adapter-attached form (#1319): its join is the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: OpcodeDecodingTestState(), landID: "opcode-test")
        let adapter = harness.adapter
        
        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")
        let playerID = PlayerID("player-1")
        
        // Connect and join
        await adapter.onConnect(sessionID: sessionID, clientID: clientID)
        let joined = try #require(try await harness.join(playerID.rawValue, session: sessionID.rawValue, client: clientID.rawValue, connect: false))
        #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
        
        // Create opcode array format action message
        // [101, requestID, typeIdentifier, payload(object)]
        let actionPayload = OpcodeDecodingTestAction(message: "Hello from opcode array")
        // Payload is now JSON object (not base64)
        let payloadDict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(actionPayload)) as! [String: Any]
        
        let actionArray: [Any] = [
            101, // opcode
            "action-req-opcode-001",
            "OpcodeDecodingTestAction",
            payloadDict
        ]
        
        let actionData = try JSONSerialization.data(withJSONObject: actionArray)
        
        // Send opcode array format message
        await adapter.onMessage(actionData, from: sessionID)
        
        // Wait a bit for processing
        // The session's inbound drain dispatched the frame; the read settles the keeper.
        await adapter.waitForInboundDrainForTesting(sessionID)
        
        // Verify action was processed
        let state = try await harness.land.state
        #expect(state.lastAction == "Hello from opcode array", "Action should be processed from opcode array format")
        try await harness.land.finish()
    }
    
    @Test("TransportAdapter decodes opcode array format event from client")
    func testDecodeOpcodeArrayEvent() async throws {
        let definition = Land(
            "opcode-event-test",
            using: OpcodeDecodingTestState.self
        ) {
            ClientEvents {
                Register(OpcodeDecodingTestIncrementEvent.self)
            }
            Rules {
                HandleEvent(OpcodeDecodingTestIncrementEvent.self) { state, _, _ in
                    state.ticks += 1
                }
            }
        }
        
        // The harness's adapter-attached form (#1319): its join is the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: OpcodeDecodingTestState(), landID: "opcode-event-test")
        let adapter = harness.adapter
        
        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")
        let playerID = PlayerID("player-1")
        
        // Connect and join
        await adapter.onConnect(sessionID: sessionID, clientID: clientID)
        let joined = try #require(try await harness.join(playerID.rawValue, session: sessionID.rawValue, client: clientID.rawValue, connect: false))
        #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
        
        // Create opcode array format event message
        // [103, direction(0=client), type, payload, rawBody?]
        // Note: Event type name should be without "Event" suffix (matches schema generation)
        let eventArray: [Any] = [
            103, // opcode
            0, // direction: fromClient
            "OpcodeDecodingTestIncrement", // Event name without "Event" suffix
            [:] // empty payload
        ]
        
        let eventData = try JSONSerialization.data(withJSONObject: eventArray)
        
        // Send opcode array format message
        await adapter.onMessage(eventData, from: sessionID)
        
        // Wait a bit for processing
        // The session's inbound drain dispatched the frame; the read settles the keeper.
        await adapter.waitForInboundDrainForTesting(sessionID)
        
        // Verify event was processed
        let state = try await harness.land.state
        #expect(state.ticks == 1, "Event should be processed from opcode array format")
        try await harness.land.finish()
    }
    
    @Test("TransportAdapter handles mixed JSON and opcode array formats")
    func testMixedFormatDecoding() async throws {
        let definition = Land(
            "mixed-format-test",
            using: OpcodeDecodingTestState.self
        ) {
            Rules {
                HandleAction(OpcodeDecodingTestAction.self) { state, action, _ in
                    state.lastAction = action.message
                    return OpcodeDecodingTestActionResponse(success: true)
                }
            }
        }
        
        // The harness's adapter-attached form (#1319): its join is the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: OpcodeDecodingTestState(), landID: "mixed-format-test")
        let adapter = harness.adapter
        
        let sessionID = SessionID("sess-1")
        let clientID = ClientID("cli-1")
        let playerID = PlayerID("player-1")
        
        // Connect and join
        await adapter.onConnect(sessionID: sessionID, clientID: clientID)
        let joined = try #require(try await harness.join(playerID.rawValue, session: sessionID.rawValue, client: clientID.rawValue, connect: false))
        #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
        
        // Test 1: Send JSON format action
        let jsonActionPayload = OpcodeDecodingTestAction(message: "JSON format")
        let jsonAction = TransportMessage.action(
            requestID: "json-action-001",
            action: ActionEnvelope(
                typeIdentifier: "OpcodeDecodingTestAction",
                payload: AnyCodable(jsonActionPayload)
            )
        )
        let jsonData = try JSONEncoder().encode(jsonAction)
        await adapter.onMessage(jsonData, from: sessionID)
        
        // The session's inbound drain dispatched the frame; the read settles the keeper.
        await adapter.waitForInboundDrainForTesting(sessionID)
        
        var state = try await harness.land.state
        #expect(state.lastAction == "JSON format", "JSON format action should be processed")
        
        // Test 2: Send opcode array format action
        let opcodeActionPayload = OpcodeDecodingTestAction(message: "Opcode array format")
        // Payload is now JSON object (not base64)
        let payloadDict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(opcodeActionPayload)) as! [String: Any]
        
        let opcodeArray: [Any] = [
            101, // opcode
            "opcode-action-001",
            "OpcodeDecodingTestAction",
            payloadDict
        ]
        
        let opcodeData = try JSONSerialization.data(withJSONObject: opcodeArray)
        await adapter.onMessage(opcodeData, from: sessionID)
        
        // The session's inbound drain dispatched the frame; the read settles the keeper.
        await adapter.waitForInboundDrainForTesting(sessionID)
        
        state = try await harness.land.state
        #expect(state.lastAction == "Opcode array format", "Opcode array format action should be processed")
        try await harness.land.finish()
    }
}
