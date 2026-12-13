// Tests/SwiftStateTreeTransportTests/MessagePackJoinMessageTests.swift
//
// Specific tests for MessagePack Join message encoding/decoding
// This tests the exact format sent by the JS SDK client

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
@testable import SwiftStateTreeMessagePack

@StateNodeBuilder
private struct MPJoinTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0
}

@Test("Client SDK MessagePack Join message can be decoded by server")
func testClientSDKMessagePackJoinFormat() throws {
    // Simulate the exact bytes sent by the JS SDK client
    // This is the format from encodeMessageArrayToMessagePack in protocol.ts:
    // [104, requestID, landType, landInstanceId?, playerID?, deviceID?, metadata?]
    
    // Create a Join message as the JS SDK would encode it
    let requestID = "join-1768434969"
    let landType = "hero-defense"
    let playerID = "measure-player"
    
    // Build the MessagePack array manually to match JS SDK output
    let array: [MessagePackValue] = [
        .int(104),                           // opcode for join
        .string(requestID),                  // requestID
        .string(landType),                   // landType
        .nil,                                // landInstanceId (null)
        .string(playerID),                   // playerID
        .nil,                                // deviceID (null)
        .nil                                 // metadata (null)
    ]
    
    let packedData = try pack(.array(array))
    
    // Print hex bytes for debugging (first 16 bytes)
    let hexString = packedData.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
    print("Packed MessagePack data (first 16 bytes): \(hexString)")
    
    // Now try to decode this with MessagePackTransportCodec like the server would
    let codec = MessagePackTransportCodec()
    
    do {
        let decoded = try codec.decode(TransportMessage.self, from: packedData)
        
        #expect(decoded.kind == .join)
        guard case .join(let joinPayload) = decoded.payload else {
            Issue.record("Expected join payload")
            return
        }
        #expect(joinPayload.requestID == requestID)
        #expect(joinPayload.landType == landType)
        #expect(joinPayload.playerID == playerID)
        
        print("✅ Successfully decoded client SDK MessagePack Join message")
    } catch {
        print("❌ Failed to decode: \(error)")
        Issue.record("Failed to decode client SDK Join message: \(error)")
        throw error
    }
}

@Test("Client SDK MessagePack Join message with UInt opcode can be decoded by server")
func testClientSDKMessagePackJoinFormatWithUIntOpcode() throws {
    // Some MessagePack implementations may encode small positive integers as unsigned.
    // Ensure the decoder accepts both int and uint opcodes.
    let requestID = "join-1768434969"
    let landType = "hero-defense"
    let playerID = "measure-player"

    let array: [MessagePackValue] = [
        .uint(104),                          // opcode for join (UInt)
        .string(requestID),
        .string(landType),
        .nil,
        .string(playerID),
        .nil,
        .nil
    ]

    let packedData = try pack(.array(array))
    let codec = MessagePackTransportCodec()

    let decoded = try codec.decode(TransportMessage.self, from: packedData)
    #expect(decoded.kind == .join)
    guard case .join(let joinPayload) = decoded.payload else {
        Issue.record("Expected join payload")
        return
    }
    #expect(joinPayload.requestID == requestID)
    #expect(joinPayload.landType == landType)
    #expect(joinPayload.playerID == playerID)
}

// "TransportAdapter can handle client SDK MessagePack Join" retired with the adapter's join frame (#1333 PR C, D1): a client's join goes
// through the router, which takes a JSON join only. LandRouterTests' "Handshake phase rejects
// MessagePack format" and "JSON join succeeds in messagepack mode" cover the join in a
// MessagePack land.

// Helper actor for recording sent messages
private actor RecordingWebSocketConnection: WebSocketConnection {
    private(set) var sentMessages: [Data] = []
    /// One arrival per recorded frame, so a test waits for the frame instead of polling for it.
    /// Open from the start: an arrival never blocks the send.
    nonisolated let arrivals: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        sentMessages.append(data)
        await arrivals.arrive()
    }

    func close() async throws { }

    func recordedMessages() async -> [Data] {
        sentMessages
    }
}

/// Waits for the connection to record its first frame: the transport's per-session task hands it
/// over after the writer's idle, and the connection reports the arrival.
private func waitForRecordedMessages(_ connection: RecordingWebSocketConnection) async -> [Data] {
    #expect(await connection.arrivals.waitForArrivals(1), "no frame reached the connection")
    return await connection.recordedMessages()
}
