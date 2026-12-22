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
// Mutants (`FLOW_PROBE_MUTANT`), each red on the Mac:
// - `tokenWaitNotMinted` (no minted waiter: refused at the gate): w1–w6, w12, w13, w16;
// - `conversationAnswerOff` (the terminal reply on every exit, nothing handed over): w1–w6,
//   w8–w13, w16, and FlowConversationReplyTests' c2–c6 and c10;
// - `callerFlowRefusesConversation` (a caller's flow refuses a conversation): w13;
// - `handoffKeepsRepliedToken` (the commit's reply and the handoff both answer): w9;
// - `conversationRunsSteps` (a conversation begins a stepping flow): w15;
// - `rewaitReadsCaller` (a wake's re-filing loses the conversation's wait): w16;
// A source mutant (not an env one, so the engine is unchanged): mint the waiter at the first
// park instead of the begin (mutant S2 of the round's list): w17; look for a step in the first
// link only (S5): w15b. Without the begin's origin check, w14's first link runs: red.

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

/// A caller's typed join: one gate that waits on "leave", then a commit.
private func callerJoin() -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    FlowProbeMachine.flow("CallerJoin", call: Int.self)
        .gate("takeover", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("leave") : .open(value) }
        .apply("commit", yields: Int.self, commits: .cancelContract) { _, gated in gated.value }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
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
        #expect(await replies(actor) == ["reply \(token) failed \(FlowError.deadline(link: 0))"])
        #expect(await actor.flows.isEmpty)
        #expect(await actor.barrierWaiterCount == 0, "the minted waiter stayed registered")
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

    // MARK: Review on d2b7e6475 and Code-1's finding

    @Test("w9: a handoff whose token the commit's own owes already reply to is dropped and counted: one answer")
    func handoffAfterTheCommitsReply() async {
        let actor = FramedFlowActor()
        await actor.send(.converse(8, value: 6, token: 4))
        let owed = await actor.owed
        #expect(owed == ["reply 4 done"], "the commit's own reply didn't stand: \(owed)")
        #expect(await actor.conversed.isEmpty, "the host answered token 4 a second time")
        #expect(await actor.doubleAnswersRefused == 1)
        await actor.send(.end)
    }

    @Test("w10: a refusal in the commit's step, through the host: the host answers it with the reason, and the engine owes nothing")
    func refusalThroughTheHost() async {
        let actor = FramedFlowActor()
        await actor.send(.converse(3, value: -1, token: 4))
        #expect(await actor.conversed == ["4 failed \(ProbeRefusal.superseded)"])
        let owed = await actor.owed
        #expect(owed.isEmpty, "the engine answered a handed-over token: \(owed)")
        await actor.send(.end)
    }

    @Test("w11: a parked instance of a definition that replies through its host, at the land's end: the engine answers with the drain exit's refusal, and the host gets nothing")
    func parkedHostReplierDrained() async {
        let actor = FramedFlowActor()
        await actor.send(.converse(6, value: 2, token: 4))
        guard await actor.fixture.reach("framed request") else { return }
        await actor.send(.end)
        let owed = await actor.owed
        #expect(owed == ["reply 4 refused landShuttingDown"], "not one answer from the engine: \(owed)")
        #expect(await actor.conversed.isEmpty, "the host was handed a drained instance's answer")
        actor.fixture.open("framed result")
    }

    @Test("w12: a newer join of the same player supersedes a parked token join: the old one answers once with its refusal, and the newer one parks")
    func supersededWhileParked() async {
        let intake: FlowLink<FlowProbeMachine> = .validate(
            "intake", supersedes: { _ in FlowScope("player p1") }, acquires: nil,
            decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let gate: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
            wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
        }
        let join = FlowDefinition<FlowProbeMachine>(
            name: "join", links: [intake, gate],
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
        let actor = FlowProbeActor([join])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await parkedOnLeave(actor) == 1)
        await actor.send(.converse(definition: 0, value: 1, token: 10))
        #expect(await replies(actor) == ["reply \(token) refused superseded"])
        #expect(await parkedOnLeave(actor) == 1, "the newer join didn't park")
        #expect(!(await actor.owedRun.contains { $0.hasPrefix("reply 10 ") }), "the newer join was answered")
        await actor.send(.end)
    }

    @Test("w13: one caller's flow, both entrances: a call and a conversation park on one key and are each answered once")
    func callersFlowTakesAConversation() async throws {
        var set = FlowSet<FlowProbeMachine>()
        let start = set.add(callerJoin())
        let actor = FlowProbeActor(set.definitions)
        let call = Task { try await actor.sendAndWait(.call(start, value: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("begun #1") else { return }
        await actor.send(.converseCall(start, value: 2, token: token))
        #expect(await parkedOnLeave(actor) == 2, "the conversation was refused by the caller's flow")
        #expect(await actor.flows.mismatches == 0)
        await actor.send(.release("leave"))
        let answer = await raceHangBound(call)
        if case .success(let value)? = answer { #expect(value == 1) } else { Issue.record("the caller wasn't answered: \(String(describing: answer))") }
        #expect(await replies(actor) == ["reply \(token) answered 2"])
        await actor.send(.end)
    }

    @Test("w14: a caller's flow begun with nobody to answer is refused at the begin, before its first link runs")
    func callersFlowRefusesNobody() async {
        var set = FlowSet<FlowProbeMachine>()
        _ = set.add(FlowProbeMachine.flow("NotedJoin", call: Int.self)
            .apply("intake", yields: Int.self) { model, value in
                model.committed.append(value)
                return value
            }
            .gate("takeover", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("leave") : .open(value) }
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, gated in gated.value }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .end())
        let actor = FlowProbeActor(set.definitions)
        await actor.send(.trigger(definition: 0, value: 3))
        #expect(await actor.flows.mismatches == 1)
        #expect(await actor.committed.isEmpty, "the first link ran for an instance with nobody to answer")
        #expect(await parkedOnLeave(actor) == 0)
        #expect(await actor.owedRun.isEmpty)
        await actor.send(.end)
    }

    @Test("w15: a conversation doesn't begin a definition with a step link: refused at the begin, with the terminal reply")
    func conversationRefusesASteppingFlow() async {
        let stepping = FlowProbeMachine.flow("Steps", call: Int.self)
            .step("wait", yields: Int.self) { _, _, step, wake, _ in
                let start = step.call as! Int
                let kind = wake.kind
                _ = consume wake
                return kind == .first ? .wait("leave") : .exit(.done(start))
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .end()
        var set = FlowSet<FlowProbeMachine>()
        let start = set.add(stepping)
        let actor = FlowProbeActor(set.definitions)
        await actor.send(.converseCall(start, value: 2, token: token))
        #expect(await actor.flows.mismatches == 1, "a conversation began a definition with a step link")
        #expect(await replies(actor) == ["reply \(token) ended"])
        #expect(await parkedOnLeave(actor) == 0)
        await actor.send(.end)
    }

    @Test("w16: a caller's wake takes a conversation's wait on the same key and files it again: still registered, its deadline kept, answered once")
    func conversationsWaitFiledAgain() async {
        let actor = FlowProbeActor([gateJoin(timeout: .seconds(5))])
        await actor.send(.converse(definition: 0, value: 2, token: token))
        let call = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await parkedOnLeave(actor) == 2)
        let deadline = await actor.flows.records.values.first { $0.replyToken == token }?.waitDeadline
        #expect(deadline != nil, "control: the conversation's wait has no deadline")
        // The caller's wake (its cancel flag, then the wake): the key's other waits are taken and
        // filed again.
        guard let caller = await actor.flows.records.values.compactMap(\.caller).first else {
            Issue.record("control: the caller's instance isn't parked")
            return
        }
        actor.board.cancel(caller)
        await actor.send(.hostStep { model, turn in model.flowCallerWake(caller, &turn) })
        _ = await raceHangBound(call)
        let refiled = await actor.flows.records.values.first { $0.replyToken == token }
        #expect(refiled?.waitKey == "leave" && refiled?.waitDeadline == deadline, "the conversation's wait wasn't filed again with its deadline")
        #expect(await actor.barrierWaiterCount == 1, "the conversation's wait was lost")
        await actor.send(.release("leave"))
        #expect(await replies(actor) == ["reply \(token) answered 2"])
        await actor.send(.end)
    }

    @Test("w17: the order is the begin's, not the park's: a conversation begun first parks after a request, behind a caller's join begun later, and is still released first")
    func orderIsTheBeginsAcrossARequest() async {
        let seen = Seen()
        let request: FlowLink<FlowProbeMachine> = .prepare(
            "fetch", deadline: nil, runsIn: .completion,
            prepare: { _, value in ProbeRequest(gate: "fetch", value: value as! Int, hostAnswers: true) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let gate: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
            seen.note("\(value) \(wake.isFirst ? "first" : "released")")
            return wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
        }
        let exits = { (name: String, links: [FlowLink<FlowProbeMachine>]) in
            FlowDefinition<FlowProbeMachine>(
                name: name, links: links,
                onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
                onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
                onCancelled: { _, _ in .failed(CancellationError()) },
                onFailure: { _, _, error in .failed(error) })
        }
        let actor = FlowProbeActor([exits("fetchThenJoin", [request, gate]), exits("join", [gate])])
        // The conversation begins first and waits in its request.
        await actor.send(.converse(definition: 0, value: 2, token: token))
        guard await actor.fixture.reach("at fetch") else { return }
        // The caller's join begins later and parks at once.
        let call = Task { try await actor.sendAndWait(.begin(definition: 1, value: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await parkedOnLeave(actor) == 1, "control: the caller's join didn't park first")
        // The request's result: the conversation reaches the gate and parks second.
        actor.fixture.open("fetch")
        guard await actor.fixture.reach("barrier wait #2") else { return }
        #expect(seen.all == ["1 first", "2 first"], "control: the parks' order")
        await actor.send(.release("leave"))
        _ = await raceHangBound(call)
        #expect(seen.all == ["1 first", "2 first", "2 released", "1 released"], "the release didn't follow the begins' order")
        #expect(await replies(actor) == ["reply \(token) answered 2"])
        await actor.send(.end)
    }

    @Test("w15b: a step link after another link: the conversation is refused at the begin, before that first link runs")
    func conversationRefusesALaterStep() async {
        let stepping = FlowProbeMachine.flow("ValidateThenSteps", call: Int.self)
            .apply("intake", yields: Int.self) { model, value in
                model.committed.append(value)
                return value
            }
            .step("wait", yields: Int.self) { _, _, step, wake, _ in
                let start = step.call as! Int
                let kind = wake.kind
                _ = consume wake
                return kind == .first ? .wait("leave") : .exit(.done(start))
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .end()
        var set = FlowSet<FlowProbeMachine>()
        let start = set.add(stepping)
        let actor = FlowProbeActor(set.definitions)
        await actor.send(.converseCall(start, value: 2, token: token))
        #expect(await actor.flows.mismatches == 1, "a conversation began a definition with a later step link")
        #expect(await actor.committed.isEmpty, "the link before the step ran")
        #expect(await replies(actor) == ["reply \(token) ended"])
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
