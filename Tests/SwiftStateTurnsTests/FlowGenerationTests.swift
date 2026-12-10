import Foundation
// `@testable`: the cases read the engine's table and the core's stale-act count.
@testable import SwiftStateTurns
import Testing

// #1266: a begin returns its instance, and a flow fenced by a generation of its host's
// (`FlowDefinition.generation`) ends with `FlowError.generationEnded` once that generation moves:
// before its next link up to the commit, at its next wake, at a worker's act (any link), and at
// the host's sweep (`flowEndStale`). The probe's generation is `FlowProbeMachine.epoch`.

// MARK: - Definitions

private func int(_ value: any FlowValue) -> Int { value as! Int }

/// The probe's generation source: the model's epoch, or nil (unfenced) for a call of 8.
private let epochSource: @Sendable (FlowProbeMachine, any FlowValue) -> UInt64? = { model, call in
    int(call) == 8 ? nil : model.epoch
}

private func definition(_ links: [FlowLink<FlowProbeMachine>], commitLink: Int,
                        fenced: Bool = true) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition(
        name: "fenced", links: links, commitLink: commitLink, kind: .flow,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) },
        generation: fenced ? epochSource : nil)
}

/// Takes a reservation (released by the forward at the exit); hands on `value * scale`.
private func intake(scale: Int = 1) -> FlowLink<FlowProbeMachine> {
    .validate("intake", supersedes: nil, acquires: "reservation", decision: FlowDecision(
        validate: { _, value in .accept(value) },
        apply: { model, value, _ in
            model.reservations += 1
            return int(value) * scale
        }))
}

/// Waits once on "leave", then opens.
private let takeover: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
    wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
}

private func insert(_ label: String = "insert") -> FlowLink<FlowProbeMachine> {
    .validate(label, supersedes: nil, acquires: nil, decision: FlowDecision(
        validate: { _, value in .accept(value) },
        apply: { model, value, _ in
            model.committed.append(int(value))
            return value
        }))
}

/// A link that moves the host's generation in the begin's own step.
private let bump: FlowLink<FlowProbeMachine> = .apply("bump") { model, _, value in
    model.epoch += 1
    return value
}

private struct Refused: Error {}

private let refuse: FlowLink<FlowProbeMachine> = .validate("refuse", supersedes: nil, acquires: nil, decision: FlowDecision(
    validate: { _, _ in .refuse(Refused()) },
    apply: { _, value, _ in value }))

/// A worker's request whose act the case holds at "at g<value>".
private func work(acts: Bool) -> FlowLink<FlowProbeMachine> {
    .prepare("work", deadline: nil, runsIn: .completion,
             prepare: { _, value in ProbeRequest(gate: "g\(value)", value: int(value), acts: acts) },
             run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) },
                                                   apply: { model, value, _ in model.committed.append(int(value)); return value }))
}

// MARK: - Helpers

private func call(_ actor: FlowProbeActor, _ value: Int, definition: Int = 0) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: definition, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

private func ended(_ began: UInt64, _ current: UInt64?) -> String {
    "\(FlowError.generationEnded(began: began, current: current))"
}

/// Moves the epoch, and sweeps when `sweeps`, in one host step.
private func moveEpoch(_ actor: FlowProbeActor, sweeps: Bool) async {
    await actor.send(.hostStep { model, turn in
        model.epoch += 1
        if sweeps { model.flowEndStale(&turn) }
    })
}

@Suite("#1266: a flow's instance and its generation fence", .timeLimit(.minutes(1)))
struct FlowGenerationTests {
    @Test("A begin returns its instance, also when it ended at once; flowIsLive tells which")
    func beginReturnsItsInstance() async {
        // Definition 0 parks on a timer; definition 1 refuses at its first link.
        let parks = definition([insert(), .after("pause", delay: .seconds(5)), insert("again")], commitLink: 0)
        let actor = FlowProbeActor([parks, definition([refuse], commitLink: 0)])
        await actor.send(.hostStep { model, turn in
            let first = model.flowBegin(0, caller: nil, value: 7, &turn).begun
            let second = model.flowBegin(1, caller: nil, value: 9, &turn).begun
            model.log.append("first \(first.map { "\($0) \(model.flowIsLive($0))" } ?? "nil")")
            model.log.append("second \(second.map { "\($0) \(model.flowIsLive($0))" } ?? "nil")")
        })
        let log = await actor.read { $0.log }
        let ids = await actor.flows.records.keys.sorted()
        #expect(ids.count == 1)
        #expect(log.first == "first \(ids.first.map { "\($0)" } ?? "?") true", "\(log)")
        #expect(log.dropFirst().first?.hasPrefix("second ") == true && log.dropFirst().first?.hasSuffix(" false") == true, "\(log)")
        #expect(log.first != log.dropFirst().first, "two begins returned one instance")
        await actor.send(.end)
    }

    @Test("A link that moves the generation in the begin's step ends the instance before its next link")
    func staleGenerationEndsBeforeTheNextLink() async {
        let actor = FlowProbeActor([definition([intake(), bump, insert()], commitLink: 2)])
        let task = call(actor, 7)
        #expect(await answer(task) == ended(0, 1))
        #expect(await actor.committed == [], "the link after the move ran")
        #expect(await actor.reservations == 0, "the reservation wasn't released")
        #expect(await actor.flows.records.isEmpty)
        await actor.send(.end)
    }

    @Test("A parked instance whose generation moved ends at its wake, before the gate runs again")
    func staleGenerationEndsAtAWake() async {
        let actor = FlowProbeActor([definition([intake(), takeover, insert()], commitLink: 2)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await moveEpoch(actor, sweeps: false)
        #expect(await actor.flows.records.count == 1, "without the sweep the instance waits for its wake")
        await actor.send(.release("leave"))
        #expect(await answer(task) == ended(0, 1))
        #expect(await actor.committed == [])
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("The host's sweep in the bump's step ends a parked stale instance and releases its acquires; a decided one goes on")
    func staleParkedInstanceReleasesItsAcquiresAtTheBump() async {
        let decided = definition([insert(), .after("pause", delay: .seconds(5)), insert("again")], commitLink: 0)
        let actor = FlowProbeActor([definition([intake(), takeover, insert()], commitLink: 2), decided])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await actor.send(.hostStep { model, turn in _ = model.flowBegin(1, caller: nil, value: 5, &turn) })
        await moveEpoch(actor, sweeps: true)
        // Read right after the bump's step, before anything wakes the parked instance.
        #expect(await actor.reservations == 0, "the sweep left the parked instance's reservation held")
        #expect(await actor.flows.records.count == 1, "the sweep ended the decided instance, or left the parked one")
        #expect(await actor.flows.records.values.first?.definition == 1)
        await actor.send(.end)
        #expect(await answer(task) == ended(0, 1))
    }

    @Test("Past its commit an instance takes no generation compare: its later links run after a move")
    func noCompareAfterCommit() async {
        let actor = FlowProbeActor([definition([insert(), .after("pause", delay: .seconds(5)), insert("again")], commitLink: 0)])
        await actor.send(.hostStep { model, turn in _ = model.flowBegin(0, caller: nil, value: 7, &turn) })
        await moveEpoch(actor, sweeps: true)
        #expect(await actor.flows.records.count == 1, "the sweep ended a decided instance")
        let timerAt = await actor.flows.records.values.first?.timerAt
        #expect(timerAt != nil, "the sweep ended a decided instance before its timer")
        guard timerAt != nil else {
            await actor.send(.end)
            return
        }
        actor.clock.advance(to: 5)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(await actor.committed == [7, 7], "a link after the commit didn't run")
        #expect(await actor.flows.records.isEmpty)
        await actor.send(.end)
    }

    @Test("A call whose source names no generation is unfenced: a move and a sweep leave it, and it commits")
    func unfencedValueIgnoresBumps() async {
        let actor = FlowProbeActor([definition([intake(), takeover, insert()], commitLink: 2)])
        let task = call(actor, 8)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await moveEpoch(actor, sweeps: true)
        #expect(await actor.flows.records.count == 1)
        await actor.send(.release("leave"))
        #expect(await answer(task) == "success 8")
        #expect(await actor.committed == [8])
        await actor.send(.end)
    }

    @Test("A worker's act after the generation moved is refused in its segment, before and after the commit; its result ends the instance",
          arguments: [false, true])
    func staleActIsRefusedInItsSegment(pastCommit: Bool) async {
        // Before: the act is the commit link's. After: an `insert` commits first, and the act's
        // request is a later link's.
        let links = pastCommit ? [intake(), insert(), work(acts: true)] : [intake(), work(acts: true)]
        let actor = FlowProbeActor([definition(links, commitLink: 1)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        await moveEpoch(actor, sweeps: false)
        actor.fixture.open("g7")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await actor.acts == [false], "the worker acted under a moved generation")
        #expect(await actor.staleActsRefused == 1)
        #expect(await answer(task) == ended(0, 1))
        #expect(await actor.committed == (pastCommit ? [7] : []), "the act's result was applied")
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("An exit in the begin's own step, after an acquire, releases it through the forward with the begin's value")
    func exitInTheBeginsStepReleasesWithTheBeginValue() async {
        // The intake hands on 70: the forward gets the begin's 7, not the links' value.
        let actor = FlowProbeActor([definition([intake(scale: 10), refuse], commitLink: 1, fenced: false)])
        let task = call(actor, 7)
        #expect(await answer(task) == "\(Refused())")
        #expect(await actor.reservations == 0, "the reservation taken in the begin's step wasn't released")
        let calls = await actor.read { $0.releaseCalls }
        #expect(calls.count == 1 && calls.first?.hasSuffix(" 7") == true, "\(calls)")
        await actor.send(.end)
    }

    @Test("A gate's opened value carries its instance to the next link (Gated.instance)")
    func gatedCarriesTheInstance() async {
        let flow = FlowProbeMachine.flow("Stamped", trigger: Int.self)
            .gate("open", yields: Int.self, maxRuns: 1) { _, value, _ in .open(value) }
            .apply("read", yields: Int.self) { model, gated in
                model.log.append("gated \(gated.instance.map { "\($0)" } ?? "nil")")
                return gated.value
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .end().definition
        let actor = FlowProbeActor([flow])
        await actor.send(.hostStep { model, turn in
            let begun = model.flowBegin(0, caller: nil, value: 3, &turn).begun
            model.log.append("begun \(begun.map { "\($0)" } ?? "nil")")
        })
        let log = await actor.read { $0.log }
        #expect(log.count == 2, "\(log)")
        if log.count == 2 { #expect(log[0].dropFirst("gated ".count) == log[1].dropFirst("begun ".count), "\(log)") }
        await actor.send(.end)
    }
}
