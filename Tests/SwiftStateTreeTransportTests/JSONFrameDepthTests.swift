// Tests/SwiftStateTreeTransportTests/JSONFrameDepthTests.swift
//
// #715: a frame the server builds on the JSON encodings (`json`, `opcodeJsonArray`) may nest at
// most `PayloadNesting.serverFrameMaxDepth` (64) arrays and objects, the bound the MessagePack
// packer applies (#697, `PackDepthTests`). A deeper frame fails its encode, so the land ends as
// for any frame that doesn't encode, instead of sending a frame a MessagePack land would refuse.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

// MARK: - A leaf that nests on JSON

private enum NestedJSONKey: String, CodingKey { case n }

/// A leaf whose `Codable` form is `depth` objects, one inside another: `{"n": {"n": ... 1}}`
/// (`depth` ≥ 1). The containers are opened in a loop, so its own `encode(to:)` doesn't recurse
/// once per level. (Foundation's `JSONEncoder` still writes nested containers recursively; the
/// depths used here stay near 64.)
/// (`NestedObjectsLeaf`'s `Codable` form is only its depth.) Its MessagePack form nests the same
/// way.
@PlainData
struct NestedJSONObjectsLeaf: _PayloadWireLeaf, Codable, Sendable, Equatable {
    let depth: Int

    init(depth: Int) {
        // Both forms write `depth` objects; at 0 the `Codable` form would still write one.
        precondition(depth >= 1, "NestedJSONObjectsLeaf needs depth >= 1")
        self.depth = depth
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: NestedJSONKey.self)
        for _ in 1..<max(depth, 1) {
            container = container.nestedContainer(keyedBy: NestedJSONKey.self, forKey: .n)
        }
        try container.encode(1, forKey: .n)
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.container(keyedBy: NestedJSONKey.self)
        var depth = 1
        while (try? container.decode(Int.self, forKey: .n)) == nil {
            container = try container.nestedContainer(keyedBy: NestedJSONKey.self, forKey: .n)
            depth += 1
        }
        self.depth = depth
    }

    func _writeWire<P: _PayloadPrimitiveWriter>(into writer: inout P) {
        for _ in 0..<depth {
            writer.object(count: 1)
            writer.key("n")
        }
        writer.int(1)
    }
}

@Payload
struct NestedJSONLeafEvent: ServerEventPayload {
    let leaf: NestedJSONObjectsLeaf
}

@Payload
struct JSONDepthAction: ActionPayload {
    typealias Response = JSONDepthReply
    let depth: Int
}

@Payload
struct JSONDepthReply: ResponsePayload {
    let leaf: NestedJSONObjectsLeaf
}

// MARK: - Measuring a JSON frame

/// The deepest nesting of arrays and objects in `data`, read by Foundation's parser (an oracle
/// independent of the check under test). Recursive: only for the shallow frames these tests
/// build.
private func jsonFrameDepth(_ data: Data) throws -> Int {
    func depth(_ value: Any) -> Int {
        if let array = value as? [Any] { return 1 + (array.map(depth).max() ?? 0) }
        if let object = value as? [String: Any] { return 1 + (object.values.map(depth).max() ?? 0) }
        return 0
    }
    return depth(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
}

/// The JSON message encoders: `json`, and `opcodeJsonArray` with and without positional payloads.
enum JSONMessageEncoderCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case json
    case opcode
    case opcodePositional
    var testDescription: String { rawValue }

    var encoder: any TransportMessageEncoder {
        switch self {
        case .json: return JSONTransportMessageEncoder()
        case .opcode: return OpcodeTransportMessageEncoder()
        case .opcodePositional: return OpcodeTransportMessageEncoder(enablePayloadCompression: true)
        }
    }
}

/// The frames of one kind a JSON message encoder writes.
enum JSONFrameKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// A server event, `encode(.event(...))`.
    case event
    /// An action response through `encode(.actionResponse(...))`.
    case responseMessage
    /// An action response through `encodeActionResponse(requestID:outcome:)`, the adapter's path.
    case responseFromOutcome
    var testDescription: String { rawValue }

    func frame(_ encoder: any TransportMessageEncoder, leafDepth: Int) throws -> Data {
        let leaf = NestedJSONObjectsLeaf(depth: leafDepth)
        switch self {
        case .event:
            return try encoder.encode(.event(event: .fromServer(event: AnyServerEvent(NestedJSONLeafEvent(leaf: leaf)))))
        case .responseMessage:
            return try encoder.encode(.actionResponse(requestID: "r1", response: AnyCodable(JSONDepthReply(leaf: leaf))))
        case .responseFromOutcome:
            let responder = try #require(encoder as? any ActionResponseFrameEncoder)
            return try responder.encodeActionResponse(requestID: "r1", outcome: .response(JSONDepthReply(leaf: leaf)))
        }
    }
}

/// The JSON state-update encoders, and the sequenced form of the object one.
enum JSONStateEncoderCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case jsonObject
    case jsonObjectSequenced
    case opcode
    var testDescription: String { rawValue }

    func frame(valueDepth: Int) throws -> Data {
        let value = (0..<valueDepth).reduce(SnapshotValue.int(1)) { inner, _ in .object(["n": inner]) }
        let update = StateUpdate.diff([StatePatch(path: "/tree", operation: .set(value))])
        let player = PlayerID("p1")
        switch self {
        case .jsonObject:
            return try JSONStateUpdateEncoder().encode(update: update, landID: "json-depth-state", playerID: player)
        case .jsonObjectSequenced:
            return try JSONStateUpdateEncoder().encode(
                update: update, landID: "json-depth-state", playerID: player, playerSlot: nil,
                scope: .perPlayer, syncSeq: 1, resync: false)
        case .opcode:
            return try OpcodeJSONStateUpdateEncoder().encode(update: update, landID: "json-depth-state", playerID: player)
        }
    }
}

// MARK: - Lands

/// A land whose tick emits a `NestedJSONLeafEvent` of `depth` objects to every player, and syncs.
private func makeNestedJSONLeafLand(depth: Int) -> LandDefinition<UntypedPayloadState> {
    Land("json-depth-event", using: UntypedPayloadState.self) {
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                if isJoinTick(ctx) { return }
                state.round += 1
                ctx.emitEvent(NestedJSONLeafEvent(leaf: NestedJSONObjectsLeaf(depth: depth)), to: .all)
                ctx.requestSyncNow()
            }
        }
        ServerEvents {
            Register(NestedJSONLeafEvent.self)
        }
    }
}

/// A land whose action answers with a leaf of `action.depth` nested objects.
private func makeJSONDepthResponseLand() -> LandDefinition<UntypedPayloadState> {
    Land("json-depth-response", using: UntypedPayloadState.self) {
        Rules {
            HandleAction(JSONDepthAction.self) {
                _, action, _ in
                JSONDepthReply(leaf: NestedJSONObjectsLeaf(depth: action.depth))
            }
        }
    }
}

/// The JSON encodings a land runs on.
private let jsonLandEncodings: [UntypedPayloadEncoding] = [.json, .opcode]

@Suite("A server-built JSON frame nests at most 64 deep, as a MessagePack one does; a deeper one ends the land (#715)",
       .serialized, .timeLimit(.minutes(1)))
struct JSONFrameDepthTests {
    // MARK: Encoders

    /// The frame's own levels sit around the leaf. They are measured on a shallow frame, so the
    /// deepest leaf that fits is exact: its frame is exactly 64 deep, and one level more throws.
    @Test("A message frame exactly 64 deep encodes; one level deeper throws TooDeep",
          arguments: JSONMessageEncoderCase.allCases, JSONFrameKind.allCases)
    func messageFrameBound(encoderCase: JSONMessageEncoderCase, kind: JSONFrameKind) throws {
        let encoder = encoderCase.encoder
        let limit = PayloadNesting.serverFrameMaxDepth
        let overhead = try jsonFrameDepth(kind.frame(encoder, leafDepth: 2)) - 2
        #expect(overhead >= 1, "the frame has levels of its own")
        let deepest = limit - overhead
        for depth in (deepest - 2)...deepest {
            let frame = try kind.frame(encoder, leafDepth: depth)
            #expect(try jsonFrameDepth(frame) == depth + overhead, "leaf \(depth)")
        }
        for depth in (deepest + 1)...(deepest + 2) {
            let error = #expect(throws: PayloadNesting.TooDeep.self, "leaf \(depth)") {
                _ = try kind.frame(encoder, leafDepth: depth)
            }
            #expect(error?.limit == limit, "leaf \(depth)")
        }
    }

    @Test("A state frame exactly 64 deep encodes; one level deeper throws TooDeep",
          arguments: JSONStateEncoderCase.allCases)
    func stateFrameBound(encoderCase: JSONStateEncoderCase) throws {
        let limit = PayloadNesting.serverFrameMaxDepth
        let overhead = try jsonFrameDepth(encoderCase.frame(valueDepth: 2)) - 2
        #expect(overhead >= 1, "the frame has levels of its own")
        let deepest = limit - overhead
        for depth in (deepest - 2)...deepest {
            #expect(try jsonFrameDepth(encoderCase.frame(valueDepth: depth)) == depth + overhead, "value \(depth)")
        }
        for depth in (deepest + 1)...(deepest + 2) {
            let error = #expect(throws: PayloadNesting.TooDeep.self, "value \(depth)") {
                _ = try encoderCase.frame(valueDepth: depth)
            }
            #expect(error?.limit == limit, "value \(depth)")
        }
    }

    // MARK: Lands

    // Leaf depths well inside (40) and past (70) the bound: a frame's own levels around the leaf
    // are far fewer than 24 (`messageFrameBound` measures them exactly).

    @Test("An event that nests past 64 ends the land with .eventEncode and sends nothing; a shallower one is sent",
          arguments: jsonLandEncodings, [(40, true), (70, false)])
    func eventDepth(encoding: UntypedPayloadEncoding, leaf: (Int, Bool)) async throws {
        let (leafDepth, fits) = leaf
        let land = try await UntypedPayloadLand.make(makeNestedJSONLeafLand(depth: leafDepth), encoding: encoding, waitsByEvent: true)
        await land.adapter.waitForOutboundIdleForTesting()
        let before = await land.transport.sends
        await land.tick()
        let label = "\(encoding), leaf \(leafDepth)"
        if fits {
            await land.keeper.waitUntilDrained()
            await land.adapter.waitForOutboundIdleForTesting()
            #expect(land.keeper.failure == nil, "\(label): \(String(describing: land.keeper.failure))")
            let frames = await land.transport.sent.dropFirst(before)
            let depths = try frames.map(jsonFrameDepth)
            #expect(depths.contains { $0 > leafDepth }, "\(label): a frame carries the event: \(depths)")
        } else {
            try #require(await land.keeper.waitForFailureForTesting(), "\(label): the land failed")
            await land.keeper.waitUntilDrained()
            // The detail is the generic "event … did not encode": that the cause is the bound
            // (`PayloadNesting.TooDeep`) is pinned by `messageFrameBound`.
            #expect(land.keeper.failure?.kind == .eventEncode, "\(label): \(String(describing: land.keeper.failure))")
            await land.adapter.waitForOutboundIdleForTesting()
            #expect(await land.transport.sends == before, "\(label): the failing tick sends nothing")
            #expect(await land.transport.closes == [SessionClose.Code.landFailed], "\(label)")
        }
    }

    @Test("A response that nests past 64 ends the land with .responseEncode and sends nothing; a shallower one is answered",
          arguments: jsonLandEncodings, [(40, true), (70, false)])
    func responseDepth(encoding: UntypedPayloadEncoding, leaf: (Int, Bool)) async throws {
        let (leafDepth, fits) = leaf
        let land = try await UntypedPayloadLand.make(makeJSONDepthResponseLand(), encoding: encoding, waitsByEvent: true)
        await land.adapter.waitForOutboundIdleForTesting()
        let before = await land.transport.sends
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: JSONDepthAction.self),
            payload: AnyCodable(JSONDepthAction(depth: leafDepth))
        )
        let frame = try land.encoding.config.makeCodec().encode(TransportMessage.action(requestID: "r1", action: envelope))
        await land.adapter.onMessage(frame, from: UntypedPayloadLand.session)
        await land.adapter.waitForOutboundIdleForTesting()
        let label = "\(encoding), leaf \(leafDepth)"
        if fits {
            await land.keeper.waitUntilDrained()
            await land.adapter.waitForOutboundIdleForTesting()
            #expect(land.keeper.failure == nil, "\(label): \(String(describing: land.keeper.failure))")
            let frames = await land.transport.sent.dropFirst(before)
            let depths = try frames.map(jsonFrameDepth)
            #expect(depths.contains { $0 > leafDepth }, "\(label): the answer carries the leaf: \(depths)")
        } else {
            try #require(await land.keeper.waitForFailureForTesting(), "\(label): the land failed")
            await land.keeper.waitUntilDrained()
            #expect(land.keeper.failure?.kind == .responseEncode, "\(label): \(String(describing: land.keeper.failure))")
            #expect(land.keeper.failure?.detail.contains("Nesting deeper than \(PayloadNesting.serverFrameMaxDepth)") == true,
                    "\(label): the depth check's refusal: \(String(describing: land.keeper.failure))")
            await land.adapter.waitForOutboundIdleForTesting()
            #expect(await land.transport.sends == before, "\(label): no answer was sent")
            #expect(await land.transport.closes == [SessionClose.Code.landFailed], "\(label)")
        }
    }
}
