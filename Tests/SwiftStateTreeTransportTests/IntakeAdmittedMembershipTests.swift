// Tests/SwiftStateTreeTransportTests/IntakeAdmittedMembershipTests.swift
//
// #1055: a frame the adapter checked against its sender's membership (#1039) reaches the
// keeper's intake later. A leave in between removes the entry, and the intake's sender check
// passes a player with no entry (the direct-caller rule), so the frame is applied. A leave and a
// join under the same IDs pass the client and session compare, so the frame is applied as the
// new membership. The window here is the tickless freeze: the actor path's intake wait (the
// plan's P1) and the core's freeze barrier (P5), which holds the input and steps its intake at
// the resume. The interleaving is forced with the freeze and its "input-held-frozen" probe,
// never timing.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct IntakeFenceState: StateNodeProtocol {
    @Sync(.broadcast) var total: Int = 0
    @Sync(.broadcast) var log: [String] = []
}

@Payload
struct IntakeFenceAdd: ActionPayload {
    typealias Response = IntakeFenceAddResponse
    let amount: Int
}

@Payload
struct IntakeFenceAddResponse: ResponsePayload {
    let total: Int
}

@Payload
struct IntakeFenceBump: ClientEventPayload {
    let amount: Int
}

/// The client input a case sends.
enum IntakeFenceInput: String, Sendable, CaseIterable, CustomTestStringConvertible {
    case action
    case clientEvent

    var testDescription: String { rawValue }
}

private func makeIntakeFenceLand() -> LandDefinition<IntakeFenceState> {
    // No Tick: a tickless land, whose intake waits while the keeper is frozen.
    Land("intake-fence", using: IntakeFenceState.self) {
        ClientEvents { Register(IntakeFenceBump.self) }
        Rules {
            OnJoin { state, _ in state.log.append("join") }
            OnLeave { state, _ in state.log.append("leave") }
            HandleAction(IntakeFenceAdd.self) { state, action, _ in
                state.total += action.amount
                state.log.append("action")
                return IntakeFenceAddResponse(total: state.total)
            }
            HandleEvent(IntakeFenceBump.self) { state, event, _ in
                state.total += event.amount
                state.log.append("event")
            }
        }
    }
}

private actor IntakeFenceTransport: Transport {
    var delegate: TransportDelegate?

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {}
    nonisolated var supportsCloseSession: Bool { true }
}

extension LiveLandTurns {
    /// Sets the core side's probe (the facade's `setInTurnProbeForTesting` sets the actor's).
    func setProbeForIntakeFence(_ probe: @escaping @Sendable (String) -> Void) {
        store.withSide { $0.probe = probe }
    }
}

extension LiveLandTurns where State == IntakeFenceState {
    func stateForIntakeFence() -> IntakeFenceState { core.read { $0.state } }
    func hasEntryForIntakeFence(_ playerID: PlayerID) -> Bool { core.read { $0.players[playerID] != nil } }
}

/// The keeper paths a row runs on: the actor path and the turn core behind the facade.
let intakeFencePaths: [LandKeeperPath] = [.actor, .core]

private struct IntakeFenceFixture {
    let path: LandKeeperPath
    let keeper: LandKeeper<IntakeFenceState>
    let adapter: TransportAdapter<IntakeFenceState>
    let transport: IntakeFenceTransport
    /// One element per "input-held-frozen": an intake suspended in the freeze's wait.
    let held: AsyncStream<Void>
    let player = PlayerID("p1")
    let client = ClientID("c1")
    let session = SessionID("s1")

    init(_ path: LandKeeperPath = .actor) async {
        self.path = path
        transport = IntakeFenceTransport()
        keeper = LandKeeperTesting.$path.withValue(path) {
            LandKeeper(definition: makeIntakeFenceLand(), initialState: IntakeFenceState(), autoStartLoops: false)
        }
        adapter = TransportAdapter<IntakeFenceState>(keeper: keeper, transport: transport, landID: "intake-fence")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        held = stream
        let probe: @Sendable (String) -> Void = { label in
            if label == "input-held-frozen" { continuation.yield() }
        }
        if let core = keeper.liveTurns {
            await core.setProbeForIntakeFence(probe)
        } else {
            await keeper.setInTurnProbeForTesting(probe)
        }
        #expect((keeper.liveTurns != nil) == (path == .core), "control: the keeper is on the path the row names")
    }

    /// The library's join: the keeper's join and the admission, in the membership queue.
    func libraryJoin() async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        let result = try await adapter.performJoin(
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client, sessionID: session, authInfo: nil
        )
        _ = try #require(result)
    }

    /// A host's join: the keeper's join, then the public `registerSession`.
    func hostJoin() async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        try await keeperJoin()
        await adapter.registerSession(sessionID: session, clientID: client, playerID: player, authInfo: nil)
    }

    /// The keeper's join alone, under the fixture's IDs.
    func keeperJoin() async throws {
        let decision = try await keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client, sessionID: session, services: LandServices()
        )
        guard case .allow = decision else {
            Issue.record("the keeper's join was denied")
            return
        }
    }

    func frame(_ input: IntakeFenceInput, amount: Int) throws -> Data {
        switch input {
        case .action:
            let envelope = ActionEnvelope(
                typeIdentifier: String(describing: IntakeFenceAdd.self),
                payload: AnyCodable(IntakeFenceAdd(amount: amount))
            )
            return try JSONEncoder().encode(TransportMessage.action(requestID: "a-\(amount)", action: envelope))
        case .clientEvent:
            return try JSONEncoder().encode(
                TransportMessage.event(event: .fromClient(event: AnyClientEvent(IntakeFenceBump(amount: amount))))
            )
        }
    }

    /// Freezes the keeper and sends a frame through the adapter. Returns once the frame passed
    /// the adapter's membership check and its intake waits in the freeze: the window.
    func sendHeld(_ input: IntakeFenceInput, amount: Int) async throws -> Task<Void, Never> {
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(600)), "control: the keeper froze")
        let data = try frame(input, amount: amount)
        let adapter = adapter
        let session = session
        let sender = Task { await adapter.onMessage(data, from: session) }
        var iterator = held.makeAsyncIterator()
        _ = await iterator.next()
        return sender
    }

    /// Releases the freeze and waits for the held frame's handling to end.
    func release(_ sender: Task<Void, Never>) async {
        await keeper.debugResume(generation: 1)
        await sender.value
    }

    func leave() async throws {
        try await keeper.leave(playerID: player, clientID: client, sessionID: session)
        #expect(await !hasEntry, "control: the leave removed the entry")
    }

    /// Whether the keeper holds an entry for the player (the core's, on the core path).
    var hasEntry: Bool {
        get async {
            if let core = keeper.liveTurns { return await core.hasEntryForIntakeFence(player) }
            return await keeper.entrySession(for: player) != nil
        }
    }

    var state: IntakeFenceState {
        get async {
            if let core = keeper.liveTurns { return await core.stateForIntakeFence() }
            return await keeper.currentState()
        }
    }
}

@Suite(
    "#1055: the keeper's intake refuses a frame whose admitted membership ended",
    .timeLimit(.minutes(1))
)
struct IntakeAdmittedMembershipTests {
    @Test(
        "T1: a frame whose sender leaves while its intake waits in the freeze isn't applied",
        arguments: IntakeFenceInput.allCases, intakeFencePaths
    )
    func leaveInWindow(_ input: IntakeFenceInput, _ path: LandKeeperPath) async throws {
        let f = await IntakeFenceFixture(path)
        try await f.libraryJoin()
        let sender = try await f.sendHeld(input, amount: 7)
        try await f.leave()
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the frame of a membership that ended isn't applied")
        #expect(state.log == ["join", "leave"])
    }

    @Test(
        "T2: a frame whose sender leaves and joins again under the same IDs in the window isn't applied as the new membership",
        arguments: IntakeFenceInput.allCases, intakeFencePaths
    )
    func rejoinInWindow(_ input: IntakeFenceInput, _ path: LandKeeperPath) async throws {
        let f = await IntakeFenceFixture(path)
        try await f.libraryJoin()
        let sender = try await f.sendHeld(input, amount: 7)
        try await f.leave()
        try await f.keeperJoin()
        #expect(await f.hasEntry, "control: the rejoin inserted an entry")
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the old membership's frame isn't applied as the new one's")
        #expect(state.log == ["join", "leave", "join"])
    }

    @Test(
        "T2k: a frame whose sender is kicked by a join under the same IDs in the window isn't applied",
        arguments: IntakeFenceInput.allCases, intakeFencePaths
    )
    func kickInWindow(_ input: IntakeFenceInput, _ path: LandKeeperPath) async throws {
        let f = await IntakeFenceFixture(path)
        try await f.libraryJoin()
        let sender = try await f.sendHeld(input, amount: 7)
        // The entry exists: this join kicks it (a leave) and inserts a new one.
        try await f.keeperJoin()
        #expect(await f.hasEntry, "control: the kicking join inserted an entry")
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the kicked membership's frame isn't applied as the new one's")
        #expect(state.log == ["join", "leave", "join"])
    }

    @Test(
        // Actor path only until PR C: the public registerSession reads `entrySession`, which the
        // facade forwards to the core from PR C on.
        "T6: a frame of a session registered through the public registerSession, whose sender leaves in the window, isn't applied",
        arguments: IntakeFenceInput.allCases
    )
    func registeredSessionLeaveInWindow(_ input: IntakeFenceInput) async throws {
        let f = await IntakeFenceFixture()
        try await f.hostJoin()
        let sender = try await f.sendHeld(input, amount: 7)
        try await f.leave()
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the frame of a membership that ended isn't applied")
        #expect(state.log == ["join", "leave"])
    }

    @Test(
        "T6r: after a same-ID rejoin and a re-registration in the window, the old frame isn't applied and a new one is",
        arguments: IntakeFenceInput.allCases
    )
    func reregistrationAfterRejoin(_ input: IntakeFenceInput) async throws {
        let f = await IntakeFenceFixture()
        try await f.hostJoin()
        let sender = try await f.sendHeld(input, amount: 7)
        try await f.leave()
        try await f.keeperJoin()
        await f.adapter.registerSession(sessionID: f.session, clientID: f.client, playerID: f.player, authInfo: nil)
        await f.release(sender)
        // The re-registered membership's own frame, after the window.
        await f.adapter.onMessage(try f.frame(input, amount: 100), from: f.session)

        let state = await f.state
        #expect(state.total == 100, "only the new membership's frame is applied")
    }

    @Test(
        "Pin: a direct keeper call with no join is applied after the player leaves in the window (the direct-caller rule)",
        arguments: IntakeFenceInput.allCases, intakeFencePaths
    )
    func directCallerKeepsTodaysRule(_ input: IntakeFenceInput, _ path: LandKeeperPath) async throws {
        let f = await IntakeFenceFixture(path)
        try await f.keeperJoin()
        #expect(await f.keeper.debugFreeze(generation: 1, timeout: .seconds(600)))
        let keeper = f.keeper
        let (player, client, session) = (f.player, f.client, f.session)
        let sender = Task {
            switch input {
            case .action:
                let envelope = ActionEnvelope(
                    typeIdentifier: String(describing: IntakeFenceAdd.self),
                    payload: AnyCodable(IntakeFenceAdd(amount: 7))
                )
                _ = try? await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
            case .clientEvent:
                try? await keeper.handleClientEvent(
                    AnyClientEvent(IntakeFenceBump(amount: 7)), playerID: player, clientID: client, sessionID: session
                )
            }
        }
        var iterator = f.held.makeAsyncIterator()
        _ = await iterator.next()
        try await f.leave()
        await f.release(sender)

        #expect(await f.state.total == 7, "an unfenced caller keeps today's rule")
    }
}
