// Tests/SwiftStateTreeTransportTests/IntakeHandoffProbeTests.swift
//
// PROBE for #1055 (Review on #1058 rev 2, MF1), not a test: removed before merge.
//
// Does a client frame on a tick land give up the executor between the adapter's membership check
// and the keeper's intake, so that an adapter leave sent as an independent job can run in
// between? No hold and no hook: the frame and the disconnect are two Tasks, and each run takes
// whichever order the executor gives it. Every run lands in one of three outcomes:
// - "dropped": the disconnect ran first; #1053's stamp check dropped the frame before the intake;
// - "intake before leave": the frame's whole path, check to intake, ran before the disconnect;
// - "window": the frame passed the check, then the leave ran, then the intake refused it (the
//   fix's `left`). Only a suspension between the check and the intake allows this.
// The counts are printed. A zero "window" count over many runs is evidence, not proof.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTransport

private actor HandoffProbeTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {}
    nonisolated var supportsCloseSession: Bool { true }
}

@Suite("PROBE #1055 MF1: a hook-free handoff between the adapter's check and the intake", .timeLimit(.minutes(5)))
struct IntakeHandoffProbeTests {
    @Test("Counts the orders a frame and an adapter disconnect take on a tick land", arguments: intakeFencePaths, IntakeFenceInput.allCases)
    func handoffCounts(_ path: LandKeeperPath, _ input: IntakeFenceInput) async throws {
        let runs = 300
        var counts: [String: Int] = [:]
        for run in 0..<runs {
            let landID = "handoff-probe-\(run)-\(UUID().uuidString)"
            let transport = HandoffProbeTransport()
            let definition = Land(landID, using: IntakeFenceState.self) {
                ClientEvents { Register(IntakeFenceBump.self) }
                Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
                Rules {
                    OnJoin { state, _ in state.log.append("join") }
                    OnLeave { state, _ in state.log.append("leave") }
                    HandleAction(IntakeFenceAdd.self) { state, action, _ in
                        state.total += action.amount
                        return IntakeFenceAddResponse(total: state.total)
                    }
                    HandleEvent(IntakeFenceBump.self) { state, event, _ in state.total += event.amount }
                }
            }
            let keeper = LandKeeperTesting.$path.withValue(path) {
                LandKeeper(definition: definition, initialState: IntakeFenceState(), autoStartLoops: false, landID: landID)
            }
            let adapter = TransportAdapter<IntakeFenceState>(keeper: keeper, transport: transport, landID: landID)
            await transport.setDelegate(adapter)
            await keeper.setTransport(adapter)
            let probes = EventLog()
            let probe: @Sendable (String) -> Void = { probes.append($0) }
            if let core = keeper.liveTurns { await core.setProbeForIntakeFence(probe) } else { await keeper.setInTurnProbeForTesting(probe) }

            let player = PlayerID("p1"), client = ClientID("c1"), session = SessionID("s1")
            await adapter.onConnect(sessionID: session, clientID: client)
            _ = try #require(try await adapter.performJoin(
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: client, sessionID: session, authInfo: nil
            ))
            let data: Data
            switch input {
            case .action:
                let envelope = ActionEnvelope(typeIdentifier: String(describing: IntakeFenceAdd.self), payload: AnyCodable(IntakeFenceAdd(amount: 7)))
                data = try JSONEncoder().encode(TransportMessage.action(requestID: "a", action: envelope))
            case .clientEvent:
                data = try JSONEncoder().encode(TransportMessage.event(event: .fromClient(event: AnyClientEvent(IntakeFenceBump(amount: 7)))))
            }
            let frame = Task { await adapter.onMessage(data, from: session) }
            let disconnect = Task { await adapter.onDisconnect(sessionID: session, clientID: client) }
            await frame.value
            await disconnect.value

            let events = probes.events
            let outcome: String
            if !events.contains(where: { $0.hasPrefix("intake-ticket ") }) {
                outcome = "dropped"
            } else if let refusal = events.first(where: { $0.hasPrefix("sender-refused ") }) {
                outcome = "window (\(refusal))"
            } else {
                outcome = "intake before leave"
            }
            counts[outcome, default: 0] += 1
        }
        let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        print("#1055 MF1 handoff probe path=\(path) input=\(input.rawValue) runs=\(runs): \(summary)")
        #expect(counts.values.reduce(0, +) == runs)
    }
}
