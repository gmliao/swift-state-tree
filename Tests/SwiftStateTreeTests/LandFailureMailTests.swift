// Tests/SwiftStateTreeTests/LandFailureMailTests.swift
//
// #1335 F5-0: a land failure found outside a turn reaches the keeper as the core's
// `landFailure` mail, which steps the core whatever the land's tick (#999).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct FailureMailState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@PlainData
struct FailureMailOutput: ResolverOutput {
    let value: Int
}

/// Never returns, and ignores cancellation, until the test's gate opens.
@PlainData
struct FailureMailStuckResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = FailureMailOutput
    static let gate = TestGate()
    func resolve(_ deps: NoServices) async throws -> FailureMailOutput {
        await Self.gate.arrive()
        return FailureMailOutput(value: 0)
    }
}

@Payload
struct FailureMailAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct FailureMailBlockingAction: ActionPayload {
    typealias Response = FailureMailAck
    let value: Int
}

/// Holds the action's synchronous handler inside the keeper's step: it says it entered, then
/// blocks its thread until the test releases it. A post from the test's thread then lands while
/// the step runs.
final class FailureMailStepHold: @unchecked Sendable {
    static let shared = FailureMailStepHold()
    let entered = EventLog()
    private let release = DispatchSemaphore(value: 0)
    /// Bounded: a release that never comes lets the thread go after the hang bound, so the row
    /// can't hold a cooperative thread forever; it then fails on its expectations. Assumes the
    /// cooperative pool has a second thread for the test's post and release: on a one-core
    /// runner the row times out at the bound instead of hanging.
    func block() {
        entered.append("entered")
        if release.wait(timeout: .now() + .seconds(60)) == .timedOut { entered.append("timed out") }
    }
    func open() { release.signal() }
}

private let mailFailure = LandFailure(kind: .syncPlan, detail: "f5-0", position: LandFailurePosition(stage: .syncPhase))

@Suite("A land failure as the core's mail (#1335 F5-0)", .timeLimit(.minutes(1)), .resolverDeadlinesOff, .serialized)
struct LandFailureMailTests {
    /// #999: on a tick land, a failure the transport reports while OnInitialize's resolvers run
    /// was queued for a tick that can't start before the initialization ends. As mail it steps
    /// the core at once: the land fails, and the join waiting for the initialization ends.
    @Test("#999: a tick land that fails during OnInitialize's resolvers ends the initialization's waiters, with the init deadline off")
    func tickLandFailureDuringInitializationEndsTheWaiters() async throws {
        defer { FailureMailStuckResolver.gate.open() }
        let definition = Land("failure-mail-999", using: FailureMailState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                OnInitialize().prepare { _, _ in FailureMailStuckResolver() } apply: { _, _, _ in }
            }
        }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on: the timeout would end the wait")
        let keeper = LandKeeper(definition: definition, initialState: FailureMailState()) // keeper-entry: allow the tick land whose OnInitialize resolver hangs is the case under test (#999); the harness settles initialization first
        let arrivals = FailureMailStuckResolver.gate.arrivalCount
        #expect(await FailureMailStuckResolver.gate.waitForArrivals(arrivals + 1), "OnInitialize's resolver never ran")
        let ended = EventLog()
        let join = Task { () -> String in
            defer { ended.append("join") }
            do {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the join waits on the held initialization (#999)
                return "joined"
            } catch {
                return "\(type(of: error))"
            }
        }
        #expect(await keeper.waitForInitializationWaitersForTesting(1), "the join never waited for the initialization")

        keeper.notePendingFailure(mailFailure)
        await keeper.submitLandFailure(mailFailure)
        #expect(await keeper.waitForFailureForTesting(hangBound: .seconds(5)), "the failure didn't end the land during the initialization")
        guard await ended.waitFor("join") else {
            Issue.record("the join waiting for the initialization was never answered"); return
        }
        let outcome = await join.value
        #expect(outcome != "joined", "a join on a land that failed during its initialization: \(outcome)")
    }

    /// A failure posted while a step runs (the adapter closes its gate on its own thread) is
    /// taken by the step's own read at the end of its apply (`finishApply`): the land fails in
    /// that step, with the failure ending the step's inputs, not in the mail step after it.
    @Test("A failure posted from another thread while an action's step runs fails the land in that step: its position ends the step's inputs")
    func failurePostedMidStepFailsThatStep() async throws {
        let hold = FailureMailStepHold.shared
        defer { hold.open() }
        let definition = Land("failure-mail-mid-step", using: FailureMailState.self) {
            Rules {
                HandleAction(FailureMailBlockingAction.self) { state, action, _ in
                    hold.block()
                    state.value = action.value
                    return FailureMailAck(ok: true)
                }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: FailureMailState()) // keeper-entry: allow the step must be held inside its synchronous handler, which the harness has no seam for
        try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the sender of the held action
        let entries = hold.entered.events.count
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: FailureMailBlockingAction.self),
            payload: AnyCodable(FailureMailBlockingAction(value: 1))
        )
        let action = Task {
            try await keeper.handleActionEnvelope(envelope, playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the action whose step is held
        }
        guard await hold.entered.waitFor({ $0.count > entries }) else {
            Issue.record("the action's handler never ran"); return
        }
        // The step is blocked in the handler: this post lands while it runs. A note alone, as
        // `closeAndNoteOutsideTurn`'s synchronous half posts before its submit: without the
        // step's own take the note waits for a later step, and none comes here.
        keeper.notePendingFailure(mailFailure)
        hold.open()
        _ = await action.result
        #expect(!hold.entered.events.contains("timed out"), "the handler's hold ran out before the release")
        #expect(await keeper.waitForFailureForTesting(hangBound: testHangBound), "the posted failure never failed the land")
        let failure = keeper.failure
        #expect(failure?.detail == mailFailure.detail, "\(String(describing: failure))")
        #expect(failure?.position.endsInputs == true, "the failure was applied by a later step, not the held one: \(String(describing: failure?.position))")
    }
}
