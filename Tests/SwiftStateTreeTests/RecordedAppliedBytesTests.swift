// Tests/SwiftStateTreeTests/RecordedAppliedBytesTests.swift
//
// #1155: a hand-built action or client event (an `AnyCodable` around the typed value, no client
// bytes) was encoded once for the handler's value and again for the record. A payload whose
// `encode(to:)` isn't a pure function of the value could then record bytes that decode to another
// value than the one the handler applied. The record must hold what was applied: the handler's
// value is decoded from the recorded bytes, as a typed input's already is (`init(typed:)`).

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

// MARK: - Fixtures

/// Counts the encodes of the tagged payloads; each encode writes the count it reached, so two
/// encodes of one value write two different tags.
enum RecordedAppliedEncodes {
    static let count = Mutex(0)

    static func next() -> Int {
        count.withLock { n in
            n += 1
            return n
        }
    }
}

/// An action whose `encode(to:)` writes `{"tag": n}`, n counting the encodes.
@Payload
struct RecordedAppliedAction: ActionPayload {
    typealias Response = RecordedAppliedAck
    let tag: Int

    init(tag: Int) { self.tag = tag }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(RecordedAppliedEncodes.next(), forKey: .tag)
    }
}

@Payload
struct RecordedAppliedAck: ResponsePayload {
    let ok: Bool
}

/// The client event with the same counting `encode(to:)`.
@Payload
struct RecordedAppliedEvent: ClientEventPayload {
    let tag: Int

    init(tag: Int) { self.tag = tag }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(RecordedAppliedEncodes.next(), forKey: .tag)
    }
}

@StateNodeBuilder
struct RecordedAppliedState: StateNodeProtocol {
    /// The tag the handler applied.
    @Sync(.broadcast)
    var applied: Int = -1

    public init() {}
}

private let recordedAppliedLandID = "recorded-applied:local"

private func makeRecordedAppliedLand() -> LandDefinition<RecordedAppliedState> {
    Land("recorded-applied", using: RecordedAppliedState.self) {
        ClientEvents {
            Register(RecordedAppliedEvent.self)
        }
        Rules {
            HandleAction(RecordedAppliedAction.self) { state, action, _ in
                state.applied = action.tag
                return RecordedAppliedAck(ok: true)
            }
            HandleEvent(RecordedAppliedEvent.self) { state, event, _ in
                state.applied = event.tag
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

/// The land with its client event registered through the public descriptor init, which has no
/// decode: the keeper decodes the event with the descriptor's type (`decodeWithDescriptorType`).
private func makeRecordedAppliedLandWithUndecodedEvents() -> LandDefinition<RecordedAppliedState> {
    let definition = makeRecordedAppliedLand()
    let registry = EventRegistry<AnyClientEvent>(registered: definition.clientEventRegistry.registered.map {
        AnyEventDescriptor(type: $0.type, eventName: $0.eventName, direction: $0.direction)
    })
    return LandDefinition(
        id: definition.id,
        stateType: definition.stateType,
        clientEventRegistry: registry,
        serverEventRegistry: definition.serverEventRegistry,
        config: definition.config,
        actionHandlers: definition.actionHandlers,
        eventHandlers: definition.eventHandlers,
        serverInputHandlers: definition.serverInputHandlers,
        duplicateHandlers: definition.duplicateHandlers,
        clientEventMismatches: definition.clientEventMismatches,
        unrecognizedNodes: definition.unrecognizedNodes,
        resolverDeclarationProblems: definition.resolverDeclarationProblems,
        lifetimeHandlers: definition.lifetimeHandlers,
        servicesType: definition.servicesType,
        acceptsServices: definition.acceptsServices
    )
}

/// The hand-built inputs a keeper takes with no client bytes: an action, and a client event
/// whose descriptor has a decode (the DSL's `Register`) or has none (the public init).
enum RecordedAppliedInput: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case action
    case clientEvent
    case undecodedClientEvent

    var isEvent: Bool { self != .action }

    /// The land this input is registered in.
    func land() -> LandDefinition<RecordedAppliedState> {
        self == .undecodedClientEvent ? makeRecordedAppliedLandWithUndecodedEvents() : makeRecordedAppliedLand()
    }

    var testDescription: String { rawValue }
}

/// The recorded payload's one field.
private struct RecordedAppliedTag: Decodable {
    let tag: Int
}

/// A JSON transport's payload shape: plain fields, including those whose JSON form could move in
/// a re-encode (an integer past 2^53, a fractional Double, a string with a slash, keys out of
/// order, a nested object).
@Payload
struct RecordedAppliedPlainAction: ActionPayload {
    typealias Response = RecordedAppliedAck
    let big: Int64
    let ratio: Double
    let path: String
    let nested: [String: Int]
}

@StateNodeBuilder
struct RecordedAppliedPlainState: StateNodeProtocol {
    /// The applied action's fields, as one string.
    @Sync(.broadcast)
    var applied: String = ""

    public init() {}
}

private func makeRecordedAppliedPlainLand() -> LandDefinition<RecordedAppliedPlainState> {
    Land("recorded-applied-plain", using: RecordedAppliedPlainState.self) {
        Rules {
            HandleAction(RecordedAppliedPlainAction.self) { state, action, _ in
                let nested = action.nested.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
                state.applied = "\(action.big)|\(action.ratio.bitPattern)|\(action.path)|\(nested)"
                return RecordedAppliedAck(ok: true)
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

// MARK: - Tests

@Suite("A hand-built input's record holds the value its handler applied (#1155)", .serialized)
struct RecordedAppliedBytesTests {
    @Test("The replayed record applies the tag the live handler applied, for an action and a client event with or without a descriptor decode",
          arguments: RecordedAppliedInput.allCases)
    func recordHoldsTheAppliedValue(input: RecordedAppliedInput) async throws {
        let keeper = LandKeeper<RecordedAppliedState>(
            definition: input.land(),
            initialState: RecordedAppliedState(),
            enableLiveStateHashRecording: true,
            autoStartLoops: false,
            landID: recordedAppliedLandID
        )
        let recorder = try #require(await keeper.getReevaluationRecorder())
        await keeper.awaitInitialization()
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: recordedAppliedLandID,
            landType: "recorded-applied",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            metadata: [:],
            landDefinitionID: "recorded-applied",
            rngSeed: await keeper.getRngSeed()
        ))
        let player = PlayerID("p"), client = ClientID("c"), session = SessionID("s")
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: player, clientID: client, sessionID: session) }
        switch input {
        case .action:
            _ = try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: RecordedAppliedAction.self),
                               payload: AnyCodable(RecordedAppliedAction(tag: 0))),
                playerID: player, clientID: client, sessionID: session
            )
        case .clientEvent, .undecodedClientEvent:
            try await keeper.handleClientEvent(AnyClientEvent(RecordedAppliedEvent(tag: 0)),
                                               playerID: player, clientID: client, sessionID: session)
        }
        await keeper.stepTickOnce()
        await keeper.waitForRecorderSubmissionsForTesting()
        let live = await keeper.currentState()
        #expect(live.applied > 0, "\(input): the live handler applied a decoded tag")

        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorded-applied-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await recorder.save(to: path)
        // The direct check: the tag the record holds is the one the live handler applied.
        let contents = try ReevaluationRecordLogReader.read(Array(Data(contentsOf: URL(fileURLWithPath: path))))
        let recordedPayloads = contents.frames.flatMap { frame in
            input.isEvent ? frame.clientEvents.map(\.payload) : frame.actions.map(\.payload)
        }
        let recordedPayload = try #require(recordedPayloads.first, "\(input): the record holds the input")
        let recordedTag = try JSONDecoder().decode(RecordedAppliedTag.self, from: recordedPayload).tag
        #expect(recordedTag == live.applied, "\(input): recorded tag \(recordedTag), live state applied \(live.applied)")
        let source = try ReevaluationRecordFile.openSource(filePath: path)
        let replay = LandKeeper<RecordedAppliedState>(
            reevaluating: input.land(),
            initialState: RecordedAppliedState(),
            source: source
        )
        try await stepRecordedTicks(replay, source)
        let replayed = await replay.currentState()
        #expect(replayed.applied == live.applied, "\(input): the record's tag is the applied one")
    }

    @Test("A JSON transport's tree applies the same value with recording on and off")
    func plainTreeAppliesTheSameValueRecordingOrNot() async throws {
        // The tree a JSON transport builds: plain values, keys in the client's order.
        let tree = AnyCodable([
            "nested": AnyCodable(["z": AnyCodable(1), "a": AnyCodable(2)]),
            "path": AnyCodable("a/b"),
            "ratio": AnyCodable(0.1),
            "big": AnyCodable(Int64(9_007_199_254_740_993)),
        ] as [String: AnyCodable])
        var applied: [Bool: String] = [:]
        for recording in [false, true] {
            let keeper = LandKeeper<RecordedAppliedPlainState>(
                definition: makeRecordedAppliedPlainLand(),
                initialState: RecordedAppliedPlainState(),
                enableLiveStateHashRecording: recording,
                autoStartLoops: false,
                landID: "recorded-applied-plain:local"
            )
            await keeper.awaitInitialization()
            let player = PlayerID("p"), client = ClientID("c"), session = SessionID("s")
            try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: player, clientID: client, sessionID: session) }
            _ = try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: RecordedAppliedPlainAction.self), payload: tree),
                playerID: player, clientID: client, sessionID: session
            )
            await keeper.stepTickOnce()
            applied[recording] = await keeper.currentState().applied
        }
        #expect(applied[false] == "9007199254740993|\(0.1.bitPattern)|a/b|a=2,z=1")
        #expect(applied[true] == applied[false])
    }
}
