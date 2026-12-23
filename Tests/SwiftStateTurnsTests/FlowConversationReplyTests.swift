import Foundation
@testable import SwiftStateTurns
import Testing

// #1736 §5.4 tier 1 (plan `Notes/plans/2026-12-21-adapter-keeper-conversations.md`, the
// maintainer's (a)): a callerless instance begun for a conversation's request owes its reply by
// token. Its commit's owes reply. Otherwise the instance's own outcome answers it once (#1746
// §6.2, the maintainer: a flow answers a caller, a conversation or nobody): a done exit with
// its value, an exit body's refusal or failure with its reason. Only the engine's own exits (a
// framework exit, which runs no exit body) owe the terminal reply. Whether a step replied is
// read from what the step commits, never from what a round staged (Review's must):
// `replySpent` is written in the commit. A failed final check or a fail-stop drops the step and
// owes nothing: the replier host's teardown answers (tier 2).
//
// The probe's owed "reply <token> …" is a reply (`FlowProbeMachine.flowReplyToken(of:)`); its
// answer is "reply <token> answered <value>" or "refused"/"failed" with the reason, and its
// terminal reply "reply <token> <end>". The repliers are typed trigger flows whose commit
// owes (`commits: .replies`, §5.2's enabler); c7 alone hand-builds a definition, to test the
// engine's own refusal of an owing link outside the commit. Mutants (`FLOW_PROBE_MUTANT`):
// `exitSkipsTerminalReply` reds c2–c6 and c10's refusal; `replySpentAtStaging` reds c7;
// `replySpentNotPersisted` reds c11.

private let token: UInt64 = 7

/// A trigger flow's exits, each answering plainly: no exit body owes.
private func ended<Carried, Waits>(_ flow: Flow<FlowProbeMachine, FlowTrigger, Int, Carried, Waits, FlowNoSignals>)
    -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .uncancellable()
        .onFailure { _, _, error in .failed(error) }
        .end()
}

/// A replier whose trigger commit (`commits: .replies`) owes `owes`; `refuses`: its validate
/// refuses; `fails`: its apply fails the land, so the step's final check fails.
private func replier(owes: [String], refuses: Bool = false, fails: ProbeBoard? = nil) -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
    ended(FlowProbeMachine.flow("Replier", trigger: Int.self)
        .validate("commit", yields: Int.self, commits: .replies) { _, value in
            refuses ? .refuse(ProbeRefusal.refused(value)) : .accept(())
        } apply: { model, value, _ in
            model.committed.append(value)
            fails?.fail("failed in the commit's apply")
            return FlowOwing(value, owes: owes)
        })
}

/// A replier that parks on a 1 s timer before its commit, which replies. (A gate's wait needs a
/// caller, so a trigger has none.)
private func parkedReplier() -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
    ended(FlowProbeMachine.flow("ParkedReplier", trigger: Int.self)
        .after("park", delay: .seconds(1))
        .apply("commit", yields: Int.self, commits: .replies) { model, value in
            model.committed.append(value)
            return FlowOwing(value, owes: ["reply \(token) done"])
        })
}

/// The engine's own acceptance (c7): `replier`'s definition hand-built again with no commit
/// link (`FlowDefinition(…)` bypasses the typed builder), so its owing link is an ordinary one
/// and the engine refuses its owes with a framework exit in the same step.
private func replyOutsideCommit() -> FlowDefinition<FlowProbeMachine> {
    let definition = replier(owes: ["reply \(token) done"]).definition
    return FlowDefinition(
        name: definition.name, links: definition.links, call: definition.call, hasCaller: definition.hasCaller,
        refusesDuringDrain: definition.refusesDuringDrain, commitLink: nil, kind: definition.kind,
        onDrain: definition.onDrain, onSuperseded: definition.onSuperseded,
        onCancelled: definition.onCancelled, onFailure: definition.onFailure)
}

/// The instance is parked, on record.
private func isParked(_ actor: FlowProbeActor) async -> Bool { await actor.flows.records.count == 1 }

/// The probe's owed commands, flattened, after `input` and anything it settles.
private func owed(_ actor: FlowProbeActor, after inputs: FlowProbeMachine.Input...) async -> [String] {
    for input in inputs { await actor.send(input) }
    return await actor.owedRun
}

@Suite("#1736 §5.4: a conversation's replier owes one reply per request", .timeLimit(.minutes(2)))
struct FlowConversationReplyTests {
    @Test("c1: a commit that replies owes that reply alone; the exit after it owes nothing")
    func committedReplyIsTheOnlyOne() async {
        let actor = FlowProbeActor([replier(owes: ["note", "reply \(token) done"]).definition])
        let got1 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got1 == ["note", "reply \(token) done"])
        #expect(await actor.flows.isEmpty)
    }

    @Test("c2: a commit that doesn't reply: the done exit answers with the flow's value, after the step's own owes")
    func doneWithoutReply() async {
        let actor = FlowProbeActor([replier(owes: ["note"]).definition])
        let got2 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got2 == ["note", "reply \(token) answered 1"])
    }

    @Test("c3: a refusal (onFailure) answers once, with its reason")
    func refusalOwesTerminal() async {
        let actor = FlowProbeActor([replier(owes: ["reply \(token) done"], refuses: true).definition])
        let got3 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got3 == ["reply \(token) failed refused(1)"])
    }

    @Test("c4: a parked replier drained answers once, with its drain exit's refusal")
    func drainOwesTerminal() async {
        let actor = FlowProbeActor([parkedReplier().definition])
        let got4 = await owed(actor, after: .converse(definition: 0, value: 1, token: token), .drain)
        #expect(got4 == [])
        #expect(await isParked(actor))
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("timer #1") else { return }
        let got5 = await actor.owedRun
        #expect(got5 == ["reply \(token) refused landShuttingDown"])
        #expect(await actor.flows.isEmpty)
    }

    @Test("c5: flowEnd(where:) answers once (a parked instance ends through its drain exit, with its refusal)")
    func flowEndOwesTerminal() async {
        let actor = FlowProbeActor([parkedReplier().definition])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        let after = await owed(actor, after: .hostStep { model, turn in _ = model.flowEnd(where: { _, _ in true }, &turn) })
        #expect(after == ["reply \(token) refused landShuttingDown"])
        #expect(await actor.flows.isEmpty)
    }

    @Test("c6: the land's end (flowEndAll) answers once (a parked instance ends through its drain exit, with its refusal)")
    func landEndOwesTerminal() async {
        let actor = FlowProbeActor([parkedReplier().definition])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        let got6 = await owed(actor, after: .end)
        #expect(got6 == ["reply \(token) refused landShuttingDown"])
    }

    @Test("c12: the land's end (flowEndAll) on a failed land owes nothing: the replier host's teardown answers (tier 2)")
    func failedLandEndOwesNothing() async {
        let board = ProbeBoard()
        let actor = FlowProbeActor([parkedReplier().definition], board: board)
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        board.fail("the land failed while the replier was parked")
        let got12 = await owed(actor, after: .end)
        #expect(got12 == [], "a failed land's flowEndAll owed a terminal reply past its failed final check")
        #expect(await actor.flows.isEmpty, "the land's end didn't end the parked instance")
    }

    @Test("c6b: a parked replier whose timer commits the reply owes that reply alone")
    func parkedCommitReplies() async {
        let actor = FlowProbeActor([parkedReplier().definition])
        await actor.send(.converse(definition: 0, value: 1, token: token))
        #expect(await isParked(actor))
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(await actor.owedRun == ["reply \(token) done"])
    }

    @Test("c11: a reply committed in one step and an end in a later step: one reply in total")
    func replyThenLaterEnd() async {
        let flow = ended(FlowProbeMachine.flow("ReplyThenPark", trigger: Int.self)
            .apply("commit", yields: Int.self, commits: .replies) { model, value in
                model.committed.append(value)
                return FlowOwing(value, owes: ["reply \(token) done"])
            }
            .after("park", delay: .seconds(1)))
        let actor = FlowProbeActor([flow.definition])
        let got = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got == ["reply \(token) done"])
        #expect(await isParked(actor))
        let after = await owed(actor, after: .hostStep { model, turn in _ = model.flowEnd(where: { _, _ in true }, &turn) })
        #expect(after == ["reply \(token) done"], "the later end owed a second, terminal reply")
        #expect(await actor.flows.isEmpty)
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
        let actor = FlowProbeActor([replier(owes: ["reply \(token) done"], fails: board).definition], board: board)
        let got8 = await owed(actor, after: .converse(definition: 0, value: 1, token: token))
        #expect(got8 == [])
    }

    @Test("c10: a typed trigger start begun with a token: its commit replies; another token's begin refused by its validate is answered with its reason")
    func typedStart() async {
        var set = FlowSet<FlowProbeMachine>()
        let start = set.add(replier(owes: ["reply \(token) done"]))
        let actor = FlowProbeActor(set.definitions)
        let got = await owed(actor, after: .fireReply(start, value: 1, token: token))
        #expect(got == ["reply \(token) done"])
        var refusing = FlowSet<FlowProbeMachine>()
        let refused = refusing.add(replier(owes: ["reply 8 done"], refuses: true))
        let other = FlowProbeActor(refusing.definitions)
        let gotRefused = await owed(other, after: .fireReply(refused, value: 1, token: 8))
        #expect(gotRefused == ["reply 8 failed refused(1)"])
    }

    /// #1767 (Code-1's case, in the core's form): two flows answer conversations with one reply
    /// type, and their exit bodies answer with the same error (a land's own `CanJoin` throwing
    /// the error that is also the leave's drain answer). The answer names the flow that ended, so
    /// each token gets its own flow's reply. Mutant: the exit passes another definition's name.
    @Test("c13: two flows refusing with the same error: each conversation's answer names its own flow")
    func answerNamesItsFlow() async {
        func refusing(_ name: String) -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
            ended(FlowProbeMachine.flow(name, trigger: Int.self)
                .validate("commit", yields: Int.self, commits: .replies) { _, value in
                    value >= 0 ? .refuse(ProbeRefusal.landShuttingDown) : .accept(())
                } apply: { model, value, _ in
                    model.committed.append(value)
                    return FlowOwing(value, owes: [])
                })
        }
        let actor = FlowProbeActor([refusing("Join").definition, refusing("Leave").definition])
        let got = await owed(actor, after: .converse(definition: 0, value: 1, token: 7), .converse(definition: 1, value: 1, token: 8))
        #expect(got == ["reply 7 Join failed landShuttingDown", "reply 8 Leave failed landShuttingDown"])
    }

    @Test("c13: two flows' done exits, and their drain exits: each answer names its own flow")
    func answerNamesItsFlowOnDoneAndDrain() async {
        func accepting(_ name: String) -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
            ended(FlowProbeMachine.flow(name, trigger: Int.self)
                .validate("commit", yields: Int.self, commits: .replies) { _, value in
                    value >= 0 ? .accept(()) : .refuse(ProbeRefusal.refused(value))
                } apply: { model, value, _ in
                    model.committed.append(value)
                    return FlowOwing(value, owes: [])
                })
        }
        let done = FlowProbeActor([accepting("Join").definition, accepting("Leave").definition])
        let gotDone = await owed(done, after: .converse(definition: 0, value: 1, token: 7), .converse(definition: 1, value: 2, token: 8))
        #expect(gotDone == ["reply 7 Join answered 1", "reply 8 Leave answered 2"])
        func parked(_ name: String) -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
            ended(FlowProbeMachine.flow(name, trigger: Int.self)
                .after("park", delay: .seconds(1))
                .apply("commit", yields: Int.self, commits: .replies) { model, value in
                    model.committed.append(value)
                    return FlowOwing(value, owes: [])
                })
        }
        let drained = FlowProbeActor([parked("Join").definition, parked("Leave").definition])
        await drained.send(.converse(definition: 0, value: 1, token: 7))
        await drained.send(.converse(definition: 1, value: 1, token: 8))
        let gotDrained = await owed(drained, after: .end)
        #expect(Set(gotDrained) == ["reply 7 Join refused landShuttingDown", "reply 8 Leave refused landShuttingDown"])
    }

    @Test("c9: an instance with no token owes no terminal reply on any exit")
    func noTokenNoTerminal() async {
        let refusing = FlowProbeActor([replier(owes: [], refuses: true).definition])
        let got9 = await owed(refusing, after: .trigger(definition: 0, value: 1))
        #expect(got9 == [])
        let parked = FlowProbeActor([parkedReplier().definition])
        await parked.send(.trigger(definition: 0, value: 1))
        #expect(await isParked(parked))
        let got10 = await owed(parked, after: .end)
        #expect(got10 == [])
    }
}
