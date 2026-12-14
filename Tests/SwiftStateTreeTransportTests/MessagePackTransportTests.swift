// Tests/SwiftStateTreeTransportTests/MessagePackTransportTests.swift
//
// Tests for MessagePack transport encoding/decoding

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
@testable import SwiftStateTreeMessagePack

@StateNodeBuilder
private struct MessagePackTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0
}

private struct DummyActionPayload: Codable, Sendable, Equatable {
    let value: Int
}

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

@Test("MessagePack codec round-trips transport payloads")
func testMessagePackCodecRoundTrip() throws {
    let codec = MessagePackTransportCodec()
    let payload = DummyActionPayload(value: 7)
    let payloadData = try JSONEncoder().encode(payload)
    let envelope = ActionEnvelope(typeIdentifier: "DummyActionPayload", payload: AnyCodable(payloadData))
    let message = TransportMessage.action(requestID: "req-1", action: envelope)

    let encoded = try codec.encode(message)
    let decoded = try codec.decode(TransportMessage.self, from: encoded)

    #expect(decoded.kind == .action)
    guard case .action(let decodedPayload) = decoded.payload else {
        Issue.record("Expected action payload")
        return
    }
    #expect(decodedPayload.requestID == "req-1")
    #expect(decodedPayload.action.typeIdentifier == "DummyActionPayload")
    
    let update = StateUpdate.diff([StatePatch(path: "/count", operation: .set(.int(5)))])
    let updateData = try codec.encode(update)
    let decodedUpdate = try codec.decode(StateUpdate.self, from: updateData)
    #expect(decodedUpdate == update)

    let snapshot = StateSnapshot(values: ["count": .int(5)])
    let snapshotData = try codec.encode(snapshot)
    let decodedSnapshot = try codec.decode(StateSnapshot.self, from: snapshotData)
    #expect(decodedSnapshot == snapshot)
}

@Test("MessagePack encoder uses same array structure as opcodeJsonArray")
func testMessagePackEncoderArrayStructure() throws {
    let opcodeEncoder = OpcodeTransportMessageEncoder()
    let msgpackEncoder = MessagePackTransportMessageEncoder()
    
    let payload = DummyActionPayload(value: 42)
    let payloadData = try JSONEncoder().encode(payload)
    let envelope = ActionEnvelope(typeIdentifier: "DummyActionPayload", payload: AnyCodable(payloadData))
    let message = TransportMessage.action(requestID: "req-1", action: envelope)
    
    // Encode with opcodeJsonArray (JSON)
    let jsonData = try opcodeEncoder.encode(message)
    let jsonArray = try JSONSerialization.jsonObject(with: jsonData) as? [Any]
    
    // Encode with MessagePack
    let msgpackData = try msgpackEncoder.encode(message)
    
    // Decode MessagePack back to array
    let msgpackArray = try unpack(msgpackData)
    guard case .array(let msgpackArrayValues) = msgpackArray else {
        Issue.record("Expected MessagePack array")
        return
    }
    
    // Convert MessagePack array to Swift array for comparison
    let msgpackSwiftArray = try msgpackArrayValues.map { value -> Any in
        try messagePackValueToAny(value)
    }
    
    // Both should have same structure (opcode, requestID, typeIdentifier, payload)
    #expect(jsonArray?.count == msgpackSwiftArray.count)
    
    // Compare opcode (first element)
    let jsonOpcode = jsonArray?[0] as? Int
    let msgpackOpcode: Int? = {
        let val = msgpackSwiftArray[0]
        if let intVal = val as? Int {
            return intVal
        } else if let int64Val = val as? Int64 {
            return Int(int64Val)
        }
        return nil
    }()
    #expect(jsonOpcode == msgpackOpcode)
    
    // Compare requestID (second element)
    let jsonRequestID = jsonArray?[1] as? String
    let msgpackRequestID = msgpackSwiftArray[1] as? String
    #expect(jsonRequestID == msgpackRequestID)
}

private func messagePackValueToAny(_ value: MessagePackValue) throws -> Any {
    switch value {
    case .nil: return NSNull()
    case .bool(let v): return v
    case .int(let v): return v
    case .uint(let v): return v
    case .float(let v): return v
    case .double(let v): return v
    case .string(let v): return v
    case .binary(let v): return v
    case .array(let arr): return try arr.map { try messagePackValueToAny($0) }
    case .map(let map): return try messagePackMapToDict(map)
    case .extended: throw NSError(domain: "TestError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Extended type not supported"])
    }
}

private func messagePackMapToDict(_ map: [MessagePackValue: MessagePackValue]) throws -> [String: Any] {
    var dict: [String: Any] = [:]
    for (key, value) in map {
        guard case .string(let keyString) = key else {
            throw NSError(domain: "TestError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Non-string key"])
        }
        dict[keyString] = try messagePackValueToAny(value)
    }
    return dict
}

// "TransportAdapter accepts MessagePack join and responds in MessagePack" retired with the adapter's join frame (#1333 PR C, D1): a client's join goes
// through the router, which takes a JSON join only. LandRouterTests' "Handshake phase rejects
// MessagePack format" and "JSON join succeeds in messagepack mode" cover the join in a
// MessagePack land.

/// Waits for the connection to record its first frame: the transport's per-session task hands it
/// over after the writer's idle, and the connection reports the arrival.
private func waitForRecordedMessages(_ connection: RecordingWebSocketConnection) async -> [Data] {
    #expect(await connection.arrivals.waitForArrivals(1), "no frame reached the connection")
    return await connection.recordedMessages()
}
