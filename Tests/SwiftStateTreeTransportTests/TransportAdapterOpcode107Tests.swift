import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTreeMessagePack
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct Opcode107TestState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0
}

@Payload
struct Opcode107IncrementEvent: ClientEventPayload {
    public init() {}
}

@Payload
struct Opcode107MessageEvent: ServerEventPayload {
    let message: String
    public init(message: String) {
        self.message = message
    }
}

actor Opcode107RecordingTransport: Transport {
    var delegate: TransportDelegate?
    private var sentMessages: [Data] = []
    private(set) var recipients: [SessionID] = []

    func setDelegate(_ delegate: TransportDelegate?) {
        self.delegate = delegate
    }

    func start() async throws { }
    func stop() async throws { }

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        if case .session(let session) = target { recipients.append(session) }
        sentMessages.append(message)
    }

    func recordedMessages() async -> [Data] {
        sentMessages
    }

    func clearMessages() async {
        recipients.removeAll()
        sentMessages.removeAll()
    }

    /// The closes with a code, in order (`closeSession(_:with:)`).
    private(set) var closes: [SessionClose] = []
    /// The sessions of those closes, in the same order (#1580: the lag pass's close order).
    private(set) var closedSessions: [SessionID] = []
    private var closeWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        closes.append(close)
        closedSessions.append(sessionID)
        let ready = closeWaiters.filter { $0.count <= closes.count }
        closeWaiters.removeAll { $0.count <= closes.count }
        for waiter in ready { waiter.continuation.resume() }
    }

    /// Returns once `count` closes have reached the transport: the adapter closes a session
    /// from a task, after the decision's turn.
    func waitForCloses(_ count: Int) async {
        if closes.count >= count { return }
        await withCheckedContinuation { closeWaiters.append((count, $0)) }
    }
}

@Test("TransportAdapter only merges broadcast events into opcode 107")
func testTransportAdapterOnlyMergesBroadcastEventsIntoOpcode107() async throws {
    let definition = Land(
        "opcode107-test",
        using: Opcode107TestState.self
    ) {
        ClientEvents {
            Register(Opcode107IncrementEvent.self)
        }
        ServerEvents {
            Register(Opcode107MessageEvent.self)
        }
        Rules {
            HandleEvent(Opcode107IncrementEvent.self) { state, _, _ in
                state.count += 1
            }
        }
    }

    let transport = Opcode107RecordingTransport()
    let encodingConfig = TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack)
    let sessionID = SessionID("sess-107")
    let clientID = ClientID("cli-107")
    let playerID = PlayerID("player-107")
    // Through the adapter harness (#1333): attached, its in-turn join, the config the bare
    // adapter had.
    let land = try await AdapterTestHarness(
        definition, initialState: Opcode107TestState(), transport: transport, landID: "opcode107-test",
        transportEnvConfig: AdapterTestHarness<Opcode107TestState>.bareAdapterEnvConfig(),
        adapterOptions: AdapterTestOptions(encodingConfig: encodingConfig))
    let adapter = land.adapter
    let joined = try #require(try await land.join(playerID.rawValue, session: sessionID.rawValue, client: clientID.rawValue))
    #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    await transport.clearMessages()

    let clientEvent = AnyClientEvent(Opcode107IncrementEvent())
    let clientMessage = TransportMessage.event(event: .fromClient(event: clientEvent))
    let encoder = MessagePackTransportMessageEncoder()
    let clientData = try encoder.encode(clientMessage)
    await adapter.onMessage(clientData, from: sessionID)
    await adapter.waitForOutboundIdleForTesting()
    // The event's turn runs on the attached keeper: settle it instead of sleeping.
    #expect(await land.land.settle() == .settled)

    let serverEvent = AnyServerEvent(Opcode107MessageEvent(message: "hello"))
    await adapter.sendEvent(serverEvent, to: .client(clientID))
    await adapter.waitForOutboundIdleForTesting()

    await adapter.syncNow()
    await adapter.waitForOutboundIdleForTesting()

    let messages = await transport.recordedMessages()
    #expect(messages.count == 2, "Expected broadcast update + targeted event")

    var opcode107Count = 0
    var opcode103Count = 0
    var opcode107EventCount: Int?

    for message in messages {
        let unpacked = try unpack(message)
        guard case .array(let array) = unpacked else {
            Issue.record("Expected MessagePack array payload")
            continue
        }
        guard case .int(let opcode) = array.first else {
            Issue.record("Expected opcode as first element")
            continue
        }

        switch opcode {
        case 107:
            opcode107Count += 1
            if array.count >= 3, case .array(let events) = array[2] {
                opcode107EventCount = events.count
            }
        case 103:
            opcode103Count += 1
        default:
            Issue.record("Unexpected opcode \(opcode)")
        }
    }

    #expect(opcode107Count == 1, "Expected one opcode 107 broadcast update")
    #expect(opcode103Count == 1, "Expected one standalone event frame")
    #expect(opcode107EventCount == 0, "Expected no merged targeted events")
    try await land.land.finish()
}

@Test("TransportAdapter sends event as separate frame when opcode 107 is on but message encoder is JSON (encodeServerEventBody returns nil)")
func testSendEventFallbackWhenBodyEncodingFails() async throws {
    // Hybrid config: state update is opcodeMessagePack (so useStateUpdateWithEvents = true),
    // but message encoder is JSON. encodeServerEventBody then returns nil (JSON bytes can't be MessagePack-unpacked).
    // We must fall back to sending the event as a separate frame instead of dropping it.
    let definition = Land(
        "opcode107-fallback-test",
        using: Opcode107TestState.self
    ) {
        ClientEvents {
            Register(Opcode107IncrementEvent.self)
        }
        ServerEvents {
            Register(Opcode107MessageEvent.self)
        }
        Rules {
            HandleEvent(Opcode107IncrementEvent.self) { state, _, _ in
                state.count += 1
            }
        }
    }

    let transport = Opcode107RecordingTransport()
    let encodingConfig = TransportEncodingConfig(message: .json, stateUpdate: .opcodeMessagePack)
    let sessionID = SessionID("sess-fallback")
    let clientID = ClientID("cli-fallback")
    let playerID = PlayerID("player-fallback")
    // Through the adapter harness (#1333): attached, its in-turn join, the config the bare
    // adapter had.
    let land = try await AdapterTestHarness(
        definition, initialState: Opcode107TestState(), transport: transport, landID: "opcode107-fallback-test",
        transportEnvConfig: AdapterTestHarness<Opcode107TestState>.bareAdapterEnvConfig(),
        adapterOptions: AdapterTestOptions(encodingConfig: encodingConfig))
    let adapter = land.adapter
    let joined = try #require(try await land.join(playerID.rawValue, session: sessionID.rawValue, client: clientID.rawValue))
    #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    await transport.clearMessages()

    let serverEvent = AnyServerEvent(Opcode107MessageEvent(message: "fallback-test"))
    await adapter.sendEvent(serverEvent, to: .client(clientID))
    await adapter.waitForOutboundIdleForTesting()

    let messages = await transport.recordedMessages()
    var foundEventFrame = false
    for message in messages {
        guard let obj = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let kind = obj["kind"] as? String, kind == "event" else {
            continue
        }
        foundEventFrame = true
        break
    }
    #expect(foundEventFrame, "Event must be sent as a separate JSON frame when body encoding fails (no silent drop)")
    try await land.land.finish()
}
