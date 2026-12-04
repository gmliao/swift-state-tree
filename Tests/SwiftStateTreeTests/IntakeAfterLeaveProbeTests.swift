// Tests/SwiftStateTreeTests/IntakeAfterLeaveProbeTests.swift
//
// Probe for #1055: a leave that lands between the adapter's submit and the keeper's intake
// removes the sender's entry, and `rejectSenderIfSuperseded` passes a player with no entry,
// so the stale action would be applied as a non-member.
//
// Hold: the freeze's intake wait (`debugWaitWhileFrozen`, "input-held-frozen"). On a tickless
// land it is the only suspension inside `submitAction` after the caller's hop and before the
// intake segment (`actionIntakeBody`), so it stands in for "between the adapter's submit and
// the keeper's intake". A leave doesn't wait on the freeze, so it completes there.

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct IntakeAfterLeaveState: StateNodeProtocol {
    @Sync(.broadcast)
    var total: Int = 0

    /// What ran, in order: "join", "leave", "action".
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@Payload
struct IntakeAfterLeaveAction: ActionPayload {
    typealias Response = IntakeAfterLeaveAck
    let amount: Int
}

@Payload
struct IntakeAfterLeaveAck: ResponsePayload {
    let ok: Bool
}

private func makeIntakeAfterLeaveDefinition() -> LandDefinition<IntakeAfterLeaveState> {
    Land("intake-after-leave", using: IntakeAfterLeaveState.self) {
        Rules {
            OnJoin { state, _ in
                state.log.append("join")
            }
            OnLeave { state, _ in
                state.log.append("leave")
            }
            HandleAction(IntakeAfterLeaveAction.self) {
                state, action, _ in
                state.total += action.amount
                state.log.append("action")
                return IntakeAfterLeaveAck(ok: true)
            }
        }
    }
}

private let p1 = PlayerID("p1"), c1 = ClientID("c1"), s1 = SessionID("s1")

private func action(_ amount: Int) -> ActionEnvelope {
    ActionEnvelope(typeIdentifier: String(describing: IntakeAfterLeaveAction.self),
                   payload: AnyCodable(IntakeAfterLeaveAction(amount: amount)))
}

@Suite("Keeper intake after the sender's leave (#1055 probe)")
struct IntakeAfterLeaveProbeTests {
    @Test("Tickless: an action submitted by a member, whose leave completes before its intake, is not applied (#1055)")
    func actionWhoseSenderLeftBeforeIntakeIsNotApplied() async throws {
        let keeper = LandKeeper<IntakeAfterLeaveState>(
            definition: makeIntakeAfterLeaveDefinition(),
            initialState: IntakeAfterLeaveState(),
            autoStartLoops: false
        )
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await keeper.entrySession(for: p1) != nil, "the sender is a member when it submits")

        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(5)))
        let signals = KeeperProbeSignals()
        await keeper.setInTurnProbeForTesting(signals.probe)

        // The adapter's call (`handleActionRequest`): submitted while the sender is a member.
        let submitted = Task {
            try await keeper.submitAction(action(7), playerID: p1, clientID: c1, sessionID: s1)
        }
        // Held after the submit's hop, before the intake segment.
        guard await signals.wait(for: "input-held-frozen") else { return }

        // The sender's leave lands in the window and completes.
        guard try await withinDeadline("the leave completes while the action is held", {
            try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        }) != nil else { return }
        #expect(await keeper.entrySession(for: p1) == nil, "the leave removed the sender's entry")

        // The intake runs now, against a state with no entry for the sender.
        await keeper.debugResume(generation: 1)
        let outcome = try await withinDeadline("the held action returns", {
            do {
                _ = try await submitted.value
                return "returned"
            } catch {
                return "threw \(error)"
            }
        })
        print("#1055 probe: submitAction \(outcome ?? "timed out")")

        let state = await keeper.currentState()
        print("#1055 probe: total=\(state.total) log=\(state.log)")
        #expect(state.total == 0, "the stale action's state change is not applied")
        #expect(!state.log.contains("action"), "the stale action's handler did not run")
    }
}
