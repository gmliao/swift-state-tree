import Foundation
@testable import SwiftStateTurns
import Testing

// #1746 §6.2 (the maintainer): a flow answers a caller, a conversation (its reply token) or
// nobody, and whoever has somebody to answer may wait. A conversation's instance parks at a gate
// on the one barrier, as a waiter the engine mints from the core's input counter at the begin,
// so it wakes in the barrier's order with callers' instances. Its own outcome answers its token
// once: a done exit with its value, an exit body's refusal with its reason. An instance with
// nobody to answer is still refused at its gate (`noCaller`).
//
// Mutants (`FLOW_PROBE_MUTANT`): `tokenWaitNotMinted` (the token instance has no waiter: refused
// at its gate) reds w1–w6; `conversationAnswerOff` (every exit owes the terminal reply, and
// nothing is handed to the host) reds w1–w6 and w8, and FlowConversationReplyTests' c2–c6 and c10.

private let token: UInt64 = 9

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}

/// A join: one gate that waits on "leave" at its first run and opens with its value after.
private func gateJoin(_ seen: Seen? = nil, timeout: Duration? = nil) -> FlowDefinition<FlowProbeMachine> {
    let gate: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
        seen?.note("\(value) \(wake.isFirst ? "first" : "released")")
        return wake.isFirst ? .wait("leave", timeout: timeout) : .open(value)
    }
    return FlowDefinition(
        name: "join", links: [gate],
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) })
}

/// The owed replies for `token`.
private func replies(_ actor: FlowProbeActor) async -> [String] {
    await actor.owedRun.filter { $0.hasPrefix("reply \(token) ") }
}

private func parkedOnLeave(_ actor: FlowProbeActor) async -> Int {
    await actor.flows.records.values.filter { $0.waitKey == "leave" }.count
}

@Suite("#1746 §6.2: a conversation's instance waits on the barrier and answers its token", .timeLimit(.minutes(2)))
struct FlowConversationWaitTests {
    @Test("w1: a token join waits at the gate, wakes in order after a caller's join begun first, and its success answers with its value")
    func waitsInOrderAndAnswers() async {
        let seen = Seen()
        let actor = FlowProbeActor([gateJoin(seen)])
        let callerJoin = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("begun #1") else { return }
        await actor.send(.converse(definition: 0, value: 2, token: token))
        #expect(await parkedOnLeave(actor) == 2, "the token instance didn't park beside the caller's")
        #expect(await actor.flows.mismatches == 0, "the token instance was refused at its gate")
        await actor.send(.release("leave"))
        let answer = await raceHangBound(callerJoin)
        #expect(seen.all == ["1 first", "2 first", "1 released", "2 released"])
        if case .success(let value)? = answer { #expect(value == 1) } else { Issue.record("the caller wasn't answered: \(String(describing: answer))") }
        #expect(await replies(actor) == ["reply \(token) answered 2"])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("w2: the order is the begin's: a token join begun before a caller's, in another step, is released first")
    func orderIsTheBegins() async {
        let seen = Seen()
        let actor = FlowProbeActor([gateJoin(seen)])
        await actor.send(.converse(definition: 0, value: 2, token: token))
        let callerJoin = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        // "begun" counts callers' begins; the conversation's was "conversed".
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await parkedOnLeave(actor) == 2)
        await actor.send(.release("leave"))
        _ = await raceHangBound(callerJoin)
        #expect(seen.all == ["2 first", "1 first", "2 released", "1 released"])
        #expect(await replies(actor) == ["reply \(token) answered 2"])
        await actor.send(.end)
    }

    @Test("w3: a parked token join ended by flowEnd(where:) answers once, with its drain exit's refusal, and leaves no barrier waiter")
    func flowEndAnswersOnce() async {
        let actor = FlowProbeActor([gateJoin()])
        await actor.send(.converse(definition: 0, value: 2, token: token))
        #expect(await parkedOnLeave(actor) == 1)
        await actor.send(.hostStep { model, turn in _ = model.flowEnd(where: { _, _ in true }, &turn) })
        #expect(await replies(actor) == ["reply \(token) refused landShuttingDown"])
        #expect(await actor.flows.isEmpty)
        #expect(await actor.barrierWaiterCount == 0, "the minted waiter stayed registered")
        await actor.send(.end)
    }

    @Test("w4: a parked token join at the land's end (flowEndAll) answers once, with its drain exit's refusal")
    func landEndAnswersOnce() async {
        let actor = FlowProbeActor([gateJoin()])
        await actor.send(.converse(definition: 0, value: 2, token: token))
        #expect(await parkedOnLeave(actor) == 1)
        await actor.send(.end)
        #expect(await replies(actor) == ["reply \(token) refused landShuttingDown"])
    }

    @Test("w5: a parked token join drained, then released: its drain seam refuses, and it answers once with that reason")
    func drainedThenReleased() async {
        let actor = FlowProbeActor([gateJoin()])
        await actor.send(.converse(definition: 0, value: 2, token: token))
        #expect(await parkedOnLeave(actor) == 1)
        await actor.send(.drain)
        await actor.send(.release("leave"))
        #expect(await replies(actor) == ["reply \(token) refused landShuttingDown"])
        await actor.send(.end)
    }

    @Test("w6: a parked token join whose wait times out answers once, with the timeout's reason")
    func timeoutAnswersOnce() async {
        let actor = FlowProbeActor([gateJoin(timeout: .seconds(1))])
        await actor.send(.converse(definition: 0, value: 2, token: token))
        #expect(await parkedOnLeave(actor) == 1)
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("wait ended #1") else { return }
        let got = await replies(actor)
        #expect(got.count == 1 && got.allSatisfy { $0.hasPrefix("reply \(token) failed ") }, "not one answer with the timeout's reason: \(got)")
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("w8: a conversation through a definition that replies through its host is handed over: the host answers it, and the engine owes nothing for it")
    func hostAnswersAConversation() async throws {
        let actor = FramedFlowActor()
        await actor.send(.converse(3, value: 6, token: 4))
        // A caller's twin through the same definition.
        #expect(try await actor.sendAndWait(.begin(3, value: 7), cancellation: .ignoresCancel) == 7)
        #expect(await actor.conversed == ["4 6"])
        #expect(await actor.handedOff == [7])
        let owed = await actor.owed
        #expect(owed.isEmpty, "the engine answered a handed-over token: \(owed)")
        await actor.send(.end)
    }

    @Test("w7: an instance with nobody to answer (no caller, no token) is still refused at its gate")
    func nobodyIsRefused() async {
        let actor = FlowProbeActor([gateJoin()])
        await actor.send(.trigger(definition: 0, value: 3))
        #expect(await actor.flows.mismatches == 1, "a gate parked an instance with nobody to answer")
        #expect(await parkedOnLeave(actor) == 0)
        #expect(await actor.owedRun.isEmpty)
        await actor.send(.end)
    }
}
