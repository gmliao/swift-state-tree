import Foundation
import Testing
import SwiftStateTreeMessagePack
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
private struct MembershipTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var tick: Int = 0
}

@Payload
private struct MembershipMessageEvent: ServerEventPayload {
    let message: String
    init(message: String) { self.message = message }
}

private actor MembershipRecordingTransport: Transport {
    var delegate: TransportDelegate?
    private var sent: [(data: Data, target: SwiftStateTreeTransport.EventTarget)] = []

    func setDelegate(_ delegate: TransportDelegate?) {
        self.delegate = delegate
    }

    func start() async throws { }
    func stop() async throws { }

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sent.append((message, target))
    }

    func recordedMessages() async -> [Data] {
        sent.map(\.data)
    }

    func recordedFrames() async -> [(data: Data, target: SwiftStateTreeTransport.EventTarget)] {
        sent
    }

    func clear() async {
        sent.removeAll()
    }
}

private func messagePackContainsString(_ value: MessagePackValue, _ needle: String) -> Bool {
    switch value {
    case .string(let text):
        return text == needle
    case .array(let values):
        return values.contains { messagePackContainsString($0, needle) }
    case .map(let pairs):
        return pairs.contains { messagePackContainsString($0.key, needle) || messagePackContainsString($0.value, needle) }
    default:
        return false
    }
}

private func frameContainsString(_ data: Data, _ needle: String) -> Bool {
    if let unpacked = try? unpack(data), messagePackContainsString(unpacked, needle) {
        return true
    }
    if let text = String(data: data, encoding: .utf8), text.contains(needle) {
        return true
    }
    return false
}

@Test("Queued targeted event is dropped after leave + rejoin")
func testQueuedTargetedEventDroppedAfterRejoin() async throws {
    let definition = Land("membership-test", using: MembershipTestState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name, without a token (#1097 step 6)
        ServerEvents {
            Register(MembershipMessageEvent.self)
        }
        Rules { }
    }
    let transport = MembershipRecordingTransport()
    let keeper = LandKeeper<MembershipTestState>(definition: definition, initialState: MembershipTestState())
    let encodingConfig = TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack)
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "membership-test",
        encodingConfig: encodingConfig
    )
    await transport.setDelegate(adapter)

    let session1 = SessionID("sess-1")
    let client1 = ClientID("cli-1")
    let player = PlayerID("p1")

    await adapter.onConnect(sessionID: session1, clientID: client1)
    try await simulateRouterJoin(
        adapter: adapter,
        keeper: keeper,
        sessionID: session1,
        clientID: client1,
        playerID: player
    )
    await transport.clear()

    await adapter.sendEvent(AnyServerEvent(MembershipMessageEvent(message: "old")), to: .player(player))
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    await adapter.onDisconnect(sessionID: session1, clientID: client1)

    let session2 = SessionID("sess-2")
    let client2 = ClientID("cli-2")
    await adapter.onConnect(sessionID: session2, clientID: client2)
    try await simulateRouterJoin(
        adapter: adapter,
        keeper: keeper,
        sessionID: session2,
        clientID: client2,
        playerID: player
    )

    await adapter.syncNow()
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")

    let messages = await transport.recordedMessages()
    var opcode103Count = 0
    for data in messages {
        let unpacked = try unpack(data)
        guard case .array(let array) = unpacked,
              case .int(let opcode) = array.first else { continue }
        if opcode == 103 { opcode103Count += 1 }
    }

    #expect(opcode103Count == 0, "Stale targeted event should not be delivered after rejoin")
}

@Test("Queued targeted event is dropped after duplicate login kicks stale session")
func testQueuedTargetedEventDroppedAfterDuplicateLoginKick() async throws {
    let definition = Land("membership-test", using: MembershipTestState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name, without a token (#1097 step 6)
        ServerEvents {
            Register(MembershipMessageEvent.self)
        }
        Rules { }
    }
    let encodingConfig = TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack)
    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone). The
    // router's join frame is JSON; the land's frames after it are MessagePack.
    let h = try await RouterJoinHarness.make(definition, initialState: { MembershipTestState() }, transportEncoding: encodingConfig)
    let adapter = h.adapter

    let sessionA = SessionID("sess-a")
    let clientA = ClientID("cli-a")
    let player = PlayerID("p1")
    let connectionA = await h.connect(sessionA, clientID: clientA)
    let joinA = TransportMessage.join(
        requestID: "join-a",
        landType: "membership-test",
        landInstanceId: nil,
        playerID: player.rawValue,
        deviceID: nil,
        metadata: nil
    )
    await h.send(try JSONEncoder().encode(joinA), from: sessionA)
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    await h.settle()
    let sentToABefore = await connectionA.frames.count

    await adapter.sendEvent(
        AnyServerEvent(MembershipMessageEvent(message: "stale-before-kick")),
        to: SwiftStateTree.EventTarget.player(player)
    )

    let sessionB = SessionID("sess-b")
    let clientB = ClientID("cli-b")
    let connectionB = await h.connect(sessionB, clientID: clientB)
    let joinB = TransportMessage.join(
        requestID: "join-b",
        landType: "membership-test",
        landInstanceId: nil,
        playerID: player.rawValue,
        deviceID: nil,
        metadata: nil
    )
    await h.send(try JSONEncoder().encode(joinB), from: sessionB)
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    await h.settle()

    // Verify lifecycle state
    let isJoinedB = await adapter.isJoined(sessionID: sessionB)
    #expect(isJoinedB, "Session B should be joined")

    let playerIDB = await adapter.getPlayerID(for: sessionB)
    #expect(playerIDB == player, "Session B should be mapped to player")

    let sessionsForPlayer = await adapter.getSessions(for: player)
    #expect(sessionsForPlayer.contains(sessionB), "Player sessions should contain session B")
    #expect(sessionsForPlayer.count == 1, "Player should have exactly one session (session A kicked)")

    let isConnectedA = await adapter.isConnected(sessionID: sessionA)
    #expect(!isConnectedA, "Session A should be disconnected")

    // Verify stale payload does not appear after duplicate-login kick path.
    let postJoinFrames = await Array(connectionA.frames.dropFirst(sentToABefore)) + connectionB.frames
    var staleSeen = false
    for frame in postJoinFrames {
        if frameContainsString(frame, "stale-before-kick") {
            staleSeen = true
        }
    }
    #expect(!staleSeen, "Stale targeted event should not be delivered after duplicate login kick")

    let sentToBBefore = await connectionB.frames.count
    await adapter.sendEvent(
        AnyServerEvent(MembershipMessageEvent(message: "fresh-after-kick")),
        to: SwiftStateTree.EventTarget.player(player)
    )

    await adapter.syncNow()
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    await h.settle()

    // Session B's frames since: the active target's.
    let frames = await Array(connectionB.frames.dropFirst(sentToBBefore))
    #expect(!frames.isEmpty, "Expected outbound messages after sync")

    var containsFreshForActiveTarget = false
    var containsStale = false
    for frame in frames {
        if frameContainsString(frame, "stale-before-kick") { containsStale = true }
        if frameContainsString(frame, "fresh-after-kick") { containsFreshForActiveTarget = true }
    }

    #expect(!containsStale, "Stale targeted event should not be delivered after duplicate login kick")
    #expect(containsFreshForActiveTarget, "Fresh targeted event should be delivered to active target")
}

/// What the adapter submits, not what reaches a connection: the row above reads the
/// connections, and the transport drops a frame to a session it closed, so a stale frame the
/// adapter submitted to the kicked session would pass there. Here the transport records every
/// submission with its target.
@Test("Queued targeted event is dropped after duplicate login kicks stale session: nothing stale is submitted")
func testQueuedTargetedEventNotSubmittedAfterDuplicateLoginKick() async throws {
    let definition = Land("membership-test", using: MembershipTestState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name, without a token (#1097 step 6)
        ServerEvents {
            Register(MembershipMessageEvent.self)
        }
        Rules { }
    }
    let transport = MembershipRecordingTransport()
    let keeper = LandKeeper<MembershipTestState>(definition: definition, initialState: MembershipTestState()) // keeper-entry: allow the row reads what the adapter submits to its own recording transport (#1495 O7)
    let encodingConfig = TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack)
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "membership-test",
        encodingConfig: encodingConfig
    )
    await transport.setDelegate(adapter)

    let sessionA = SessionID("sess-a")
    let clientA = ClientID("cli-a")
    let player = PlayerID("p1")
    await adapter.onConnect(sessionID: sessionA, clientID: clientA)
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: sessionA, clientID: clientA, playerID: player)
    await transport.clear()

    await adapter.sendEvent(
        AnyServerEvent(MembershipMessageEvent(message: "stale-before-kick")),
        to: SwiftStateTree.EventTarget.player(player)
    )

    // B joins as the same player: the join takes over and kicks A.
    let sessionB = SessionID("sess-b")
    let clientB = ClientID("cli-b")
    await adapter.onConnect(sessionID: sessionB, clientID: clientB)
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: sessionB, clientID: clientB, playerID: player)

    #expect(await adapter.isJoined(sessionID: sessionB), "Session B should be joined")
    #expect(!(await adapter.isJoined(sessionID: sessionA)), "Session A should be kicked")
    #expect(await adapter.getSessions(for: player) == [sessionB], "Player should map to session B alone")

    let fresh = "fresh-after-kick"
    await adapter.sendEvent(
        AnyServerEvent(MembershipMessageEvent(message: fresh)),
        to: SwiftStateTree.EventTarget.player(player)
    )
    await adapter.syncNow()
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")

    let submitted = await transport.recordedFrames()
    let stale = submitted.filter { frameContainsString($0.data, "stale-before-kick") }
    #expect(stale.isEmpty, "The stale targeted event was submitted: \(stale.map(\.target))")
    let freshTargets = submitted.filter { frameContainsString($0.data, fresh) }.map(\.target)
    #expect(!freshTargets.isEmpty, "The fresh targeted event wasn't submitted")
    for target in freshTargets {
        switch target {
        case .player(let pid) where pid == player: break
        case .session(let sid) where sid == sessionB: break
        default: Issue.record("The fresh targeted event was submitted to \(target), not to the active session")
        }
    }
    await keeper.forceShutdown()
}
