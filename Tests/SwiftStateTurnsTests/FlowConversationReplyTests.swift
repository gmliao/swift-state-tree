import Foundation
@testable import SwiftStateTurns
import Testing

// #1736 §5.4 tier 1 (plan `Notes/plans/2026-12-21-adapter-keeper-conversations.md`, the
// maintainer's (a)): a callerless instance begun for a conversation's request owes its reply by
// token. Its commit's owes reply; every other exit the engine makes owes the terminal reply,
// once. Whether a step replied is read from what the step commits, never from what a round
// staged (Review's must): `replySpent` is written in the commit. A failed final check or a
// fail-stop drops the step and owes nothing: the replier host's teardown answers (tier 2).
//
// The probe's owed "reply <token> …" is a reply (`FlowProbeMachine.flowReplyToken(of:)`); its
// terminal reply is "reply <token> <end>". Mutants (`FLOW_PROBE_MUTANT`):
// `exitSkipsTerminalReply` reds c2–c6; `replySpentAtStaging` reds c7.

private let token: UInt64 = 7

/// The four exits, each answering plainly: no exit body owes. The definition is hand-built
/// again as a trigger's (`hasCaller: false`, which a callerless begin needs), keeping its owing
/// commit link: the typed builder offers an owing commit only on a caller's flow today, so the
/// engine's rows build the replier this way.
private func ended<Carried, Waits>(commitLink keep: Bool = true, _ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, Waits, FlowNoSignals>
                                   ) -> FlowDefinition<FlowProbeMachine> {
    let definition = flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
    return FlowDefinition(
        name: definition.name, links: definition.links, call: definition.call, hasCaller: false,
        refusesDuringDrain: definition.refusesDuringDrain, commitLink: keep ? definition.commitLink : nil, kind: definition.kind,
        onDrain: definition.onDrain, onSuperseded: definition.onSuperseded,
        onCancelled: definition.onCancelled, onFailure: definition.onFailure)
}

/// A replier whose commit owes `owes`; `refuses`: its validate refuses; `fails`: its apply
/// fails the land, so the step's final check fails.
private func replier(owes: [String], refuses: Bool = false, fails: ProbeBoard? = nil, commitLink: Bool = true) -> FlowDefinition<FlowProbeMachine> {
    ended(commitLink: commitLink, FlowProbeMachine.flow("Replier", call: Int.self)
        .validate("commit", yields: Int.self, commits: .cancelContract) { _, value in
            refuses ? .refuse(ProbeRefusal.refused(value)) : .accept(())
        } apply: { model, value, _ in
            model.committed.append(value)
            fails?.fail("failed in the commit's apply")
            return FlowOwing(value, owes: owes)
        })
}

/// A replier that parks on a 1 s timer before its commit, which replies. (A gate's wait needs a
/// caller: a callerless instance that reaches one ends at once.)
private func parkedReplier() -> FlowDefinition<FlowProbeMachine> {
    let parked = FlowProbeMachine.flow("ParkedReplier", call: Int.self).after("park", delay: .seconds(1))
    return ended(parked.apply("commit", yields: Int.self, commits: .cancelContract) { model, value in
        model.committed.append(value)
        return FlowOwing(value, owes: ["reply \(token) done"])
    })
}

/// The instance is parked, on record.
private func isParked(_ actor: FlowProbeActor) async -> Bool { await actor.flows.records.count == 1 }

/// `replier(owes:)` hand-built again with no commit link, so its owing link is an ordinary one:
/// the engine refuses its owes with a framework exit in the same step.
private func replyOutsideCommit() -> FlowDefinition<FlowProbeMachine> {
    replier(owes: ["reply \(token) done"], commitLink: false)
}

/// The probe's owed commands, flattened, after `input` and anything it settles.
private func owed(_ actor: FlowProbeActor, after inputs: FlowProbeMachine.Input...) async -> [String] {
    for input in inputs { await actor.send(input) }
    return await actor.owedRun
}

@Suite("#1736 §5.4: a conversation's replier owes one reply per request", .timeLimit(.minutes(2)))
struct FlowConversationReplyTests {
    @Test("c1: a commit that replies owes that reply alone; the exit after it owes nothing")
    func committedReplyIsTheOnlyOne() async {
        let actor = FlowProbeActor([replier(owes: ["note", "reply \(token) done"])])
        let got1 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got1 == ["note", "reply \(token) done"])
        #expect(await actor.flows.isEmpty)
    }

    @Test("c2: a commit that doesn't reply: the done exit owes the terminal reply, after the step's own owes")
    func doneWithoutReply() async {
        let actor = FlowProbeActor([replier(owes: ["note"])])
        let got2 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got2 == ["note", "reply \(token) unanswered"])
    }

    @Test("c3: a refusal (onFailure) owes the terminal reply once")
    func refusalOwesTerminal() async {
        let actor = FlowProbeActor([replier(owes: ["reply \(token) done"], refuses: true)])
        let got3 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got3 == ["reply \(token) failed"])
    }

    @Test("c4: a parked replier drained owes the terminal reply once")
    func drainOwesTerminal() async {
        let actor = FlowProbeActor([parkedReplier()])
        let got4 = await owed(actor, after: .converse(definition: 0, value: 1, token: token), .drain)
        #expect(got4 == [])
        #expect(await isParked(actor))
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("timer #1") else { return }
        let got5 = await actor.owedRun
        #expect(got5 == ["reply \(token) drained"])
        #expect(await actor.flows.isEmpty)
    }

    @Test("c5: flowEnd(where:) owes the terminal reply once (a parked instance ends through its drain exit)")
    func flowEndOwesTerminal() async {
        let actor = FlowProbeActor([parkedReplier()])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        let after = await owed(actor, after: .hostStep { model, turn in _ = model.flowEnd(where: { _, _ in true }, &turn) })
        #expect(after == ["reply \(token) drained"])
        #expect(await actor.flows.isEmpty)
    }

    @Test("c6: the land's end (flowEndAll) owes the terminal reply once (a parked instance ends through its drain exit)")
    func landEndOwesTerminal() async {
        let actor = FlowProbeActor([parkedReplier()])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        let got6 = await owed(actor, after: .end)
        #expect(got6 == ["reply \(token) drained"])
    }

    @Test("c6b: a parked replier whose timer commits the reply owes that reply alone")
    func parkedCommitReplies() async {
        let actor = FlowProbeActor([parkedReplier()])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(await actor.owedRun == ["reply \(token) done"])
    }

    @Test("c7 (Review's must): a reply staged and dropped by a framework exit in the same step: exactly one terminal reply")
    func stagedReplyDroppedOwesTerminal() async {
        let actor = FlowProbeActor([replyOutsideCommit()])
        let got7 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got7 == ["reply \(token) ended"])
    }

    @Test("c8: a failed final check owes nothing: the replier host's teardown answers (tier 2)")
    func failedFinalCheckOwesNothing() async {
        let board = ProbeBoard()
        let actor = FlowProbeActor([replier(owes: ["reply \(token) done"], fails: board)], board: board)
        let got8 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got8 == [])
    }

    @Test("c9: an instance with no token owes no terminal reply on any exit")
    func noTokenNoTerminal() async {
        let refusing = FlowProbeActor([replier(owes: [], refuses: true)])
        let got9 = await owed(refusing, after: .trigger(definition: 0, value: 1))
        #expect(got9 == [])
        let parked = FlowProbeActor([parkedReplier()])
        await parked.send(.trigger(definition: 0, value: 1))
        #expect(await isParked(parked))
        let got10 = await owed(parked, after: .end)
        #expect(got10 == [])
    }
}
