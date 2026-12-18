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

/// A count an exit body can bump (exit bodies can't write the model).
private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// A task a gate body cancels on its first run: the core's cancel lands before part 3 files the wait.
private final class CancelOnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Int, any Error>?
    func set(_ task: Task<Int, any Error>) { lock.withLock { self.task = task } }
    func cancel() { lock.withLock { task }?.cancel() }
}

private func definition(_ links: [FlowLink<FlowProbeMachine>], commitLink: Int,
                        fenced: Bool = true, cancelled: Count = Count(), failed: Count = Count()) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition(
        name: "fenced", links: links, commitLink: commitLink, kind: .flow,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
        onCancelled: { _, _ in
            cancelled.bump()
            return .failed(CancellationError())
        },
        onFailure: { _, _, error in
            failed.bump()
            return .failed(error)
        },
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
private let bump: FlowLink<FlowProbeMachine> = .apply("bump") { (model: inout FlowProbeMachine, value: any FlowValue) -> any FlowValue in
    model.epoch += 1
    return value
}

private struct Refused: Error {}

private let refuse: FlowLink<FlowProbeMachine> = .validate("refuse", supersedes: nil, acquires: nil, decision: FlowDecision(
    validate: { _, _ in .refuse(Refused()) },
    apply: { _, value, _ in value }))

/// A worker's request whose act the case holds at "at g<value>".
private func work(acts: Bool, returnsNil: ProbeNilResult = .never, actsTwice: Bool = false, hostDropsResult: Bool = false,
                  rethrowsEnded: Bool = false) -> FlowLink<FlowProbeMachine> {
    .prepare("work", deadline: nil, runsIn: .completion,
             prepare: { _, value in ProbeRequest(gate: "g\(value)", value: int(value), acts: acts, returnsNil: returnsNil,
                                                 actsTwice: actsTwice, hostDropsResult: hostDropsResult,
                                                 rethrowsGenerationEnded: rethrowsEnded) },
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

@Suite("#1266: a flow's instance and its generation fence", .timeLimit(.minutes(2)))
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

    @Test("A caller's wake ends a stale uncancelled peer on its key through its seam and releases its acquire, instead of filing it again")
    func callerWakeEndsStaleUncancelledPeerAndReleasesItsAcquire() async throws {
        let actor = FlowProbeActor([definition([intake(), takeover, insert()], commitLink: 2)])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let second = call(actor, 2)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let a = try #require(await actor.flows.records.values.first { int($0.value) == 1 }?.caller)
        await moveEpoch(actor, sweeps: false)
        actor.board.cancel(a)
        await actor.send(.wake(a))
        #expect(await actor.flows.records.isEmpty, "the stale peer was filed again")
        #expect(await actor.reservations == 0, "the stale peer's reservation is still held")
        #expect(await actor.barrierWaiters == 0)
        // The end first: a caller still waiting is answered there, not after the hang bound.
        await actor.send(.end)
        #expect(await answer(second) == ended(0, 1))
        #expect(await answer(first) == ended(0, 1))
    }

    enum WaitCancel: String, CaseIterable, Sendable { case withdrawn, refusedAtFiling }

    @Test("A stale instance whose wait ends by its caller's cancel takes the framework's answer: onCancelled doesn't run",
          arguments: WaitCancel.allCases)
    func staleWaitCancellationSkipsOnCancelled(_ path: WaitCancel) async throws {
        let cancelled = Count()
        let canceller = CancelOnGate()
        let moved = Count()
        let gate: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
            if path == .refusedAtFiling, wake.isFirst {
                // In the begin's step, after this link's compare: the generation moves and the
                // caller's cancel lands before part 3 files the wait, which the core refuses.
                moved.bump()
                canceller.cancel()
            }
            return wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
        }
        let source: @Sendable (FlowProbeMachine, any FlowValue) -> UInt64? = { model, _ in
            path == .withdrawn ? model.epoch : UInt64(moved.count)
        }
        let actor = FlowProbeActor([FlowDefinition(
            name: "fenced", links: [intake(), gate, insert()], commitLink: 2, kind: .flow,
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in
                cancelled.bump()
                return .failed(CancellationError())
            },
            onFailure: { _, _, error in .failed(error) },
            generation: source)])
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 7), cancellation: .cancelsCall) }
        canceller.set(task)
        if path == .withdrawn {
            try #require(await actor.fixture.reach("barrier wait #1"))
            await moveEpoch(actor, sweeps: false)
            task.cancel()
        }
        let outcome = await answer(task)
        #expect(outcome == "cancelled" || outcome == ended(0, 1), "\(outcome)")
        await actor.send(.noop)
        #expect(cancelled.count == 0, "onCancelled ran for a stale instance")
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.records.isEmpty)
        await actor.send(.end)
    }

    @Test("A post-commit act that ran before the move reports its result after it: the links after it run (an effect is reported, never dropped)")
    func acceptedPostCommitActIsNotRefusedAtResult() async throws {
        let failed = Count()
        let fixture = Fixture()
        let actor = FlowProbeActor([definition([intake(), insert(), work(acts: true), insert("after")], commitLink: 1, failed: failed)],
                                   fixture: fixture, holdReturn: { _ in await fixture.wait("return") })
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [true])
        await moveEpoch(actor, sweeps: false)
        actor.fixture.open("return")
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7, 7, 7], "the result's links didn't run after the move")
        #expect(failed.count == 0)
        await actor.send(.end)
    }

    @Test("A stale post-commit act whose worker then throws still ends with the generation's error (flowRun replaces the throw), and no exit body runs")
    func throwAfterStalePostCommitActEndsWithGenerationError() async throws {
        let failed = Count()
        let cancelled = Count()
        let actor = FlowProbeActor([definition([intake(), insert(), work(acts: true, returnsNil: .afterARefusedAct)], commitLink: 1,
                                               cancelled: cancelled, failed: failed)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        await moveEpoch(actor, sweeps: false)
        actor.fixture.open("g7")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [false])
        #expect(await answer(task) == ended(0, 1))
        #expect(failed.count == 0, "onFailure saw the generation's refusal")
        #expect(cancelled.count == 0)
        #expect(await actor.committed == [7])
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("Only the generation refusal rides on the completion: an act refused for its caller's cancel ends through onCancelled")
    func cancelledActIsNotAGenerationRefusal() async throws {
        let cancelled = Count()
        let failed = Count()
        let actor = FlowProbeActor([definition([intake(), work(acts: true)], commitLink: 1, cancelled: cancelled, failed: failed)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        let caller = try #require(await actor.flows.records.values.first?.caller)
        actor.board.cancel(caller)
        actor.fixture.open("g7")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [false])
        #expect(await answer(task) == "cancelled")
        #expect(cancelled.count == 1, "the cancel's refusal took the framework's answer")
        #expect(failed.count == 0)
        await actor.send(.end)
    }

    @Test("A worker that rethrows another flow's generationEnded, with no refused act, fails through onFailure")
    func rethrownGenerationEndedReachesOnFailure() async throws {
        let failed = Count()
        let actor = FlowProbeActor([definition([intake(), work(acts: false, rethrowsEnded: true)], commitLink: 1, failed: failed)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        #expect(await answer(task) == ended(9, 10))
        #expect(failed.count == 1, "a worker's own generationEnded was taken as the engine's stale completion")
        await actor.send(.end)
    }

    @Test("A post-commit worker's first act writes, the generation moves, its second act is refused: the instance ends with the generation's error")
    func postCommitFirstWriteThenStaleActEndsTheInstance() async throws {
        let failed = Count()
        let fixture = Fixture()
        let actor = FlowProbeActor([definition([intake(), insert(), work(acts: true, actsTwice: true), insert("after")], commitLink: 1,
                                               failed: failed)],
                                   fixture: fixture, holdReturn: { _ in await fixture.wait("return") })
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        try #require(await actor.fixture.reach("acted 1"))
        await moveEpoch(actor, sweeps: false)
        actor.fixture.open("return")
        try #require(await actor.fixture.reach("acted 2"))
        #expect(await actor.acts == [true, false])
        #expect(await answer(task) == ended(0, 1))
        #expect(await actor.committed == [7], "the link after the stale act ran")
        #expect(failed.count == 0)
        await actor.send(.end)
    }

    @Test("A host whose perform drops flowRun's result after a stale act loses the name: noResult through onFailure (#1207's path)")
    func droppedResultAfterStaleActEndsWithNoResult() async throws {
        let failed = Count()
        let actor = FlowProbeActor([definition([intake(), insert(), work(acts: true, hostDropsResult: true)], commitLink: 1, failed: failed)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        await moveEpoch(actor, sweeps: false)
        actor.fixture.open("g7")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await answer(task) == "\(FlowError.noResult(link: 2))")
        #expect(failed.count == 1)
        await actor.send(.end)
    }
    @Test("PR B: a begin admitted before a move steps after it (parked behind a held key) and ends at its begin with the admission's generation")
    func beginAdmittedBeforeTheBumpEndsAtItsBegin() async throws {
        let failed = Count()
        let actor = FlowProbeActor([definition([intake(), insert()], commitLink: 1, failed: failed)])
        await actor.send(.holdLand("hold"))
        try #require(await actor.fixture.reach("at hold"))
        let task = Task { try await actor.sendAndWait(.beginHeld(definition: 0, value: 7), cancellation: .ignoresCancel) }
        // Parked: the begin hasn't stepped.
        try #require(await waitForParked(actor))
        await moveEpoch(actor, sweeps: true)
        actor.fixture.open("hold")
        #expect(await answer(task) == ended(0, 1))
        #expect(await actor.committed == [], "the begin admitted before the move ran its links")
        #expect(await actor.reservations == 0)
        #expect(failed.count == 0)
        await actor.send(.end)
    }

    @Test("PR B: a begin admitted after a move is stamped with the moved generation and runs")
    func beginAdmittedAfterTheBumpRuns() async throws {
        let actor = FlowProbeActor([definition([intake(), insert()], commitLink: 1)])
        await actor.send(.holdLand("hold"))
        try #require(await actor.fixture.reach("at hold"))
        await moveEpoch(actor, sweeps: true)
        let task = Task { try await actor.sendAndWait(.beginHeld(definition: 0, value: 7), cancellation: .ignoresCancel) }
        try #require(await waitForParked(actor))
        actor.fixture.open("hold")
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7])
        await actor.send(.end)
    }

    @Test("PR B r1: an input whose value isn't the definition's call type gets no stamp: its source isn't run, and the begin answers the mismatch")
    func wrongCallTypeSkipsAdmissionSourceAndRepliesMismatch() async {
        let reads = Count()
        // Erased, so a source run on the wrong value counts instead of trapping on a cast.
        let flow = FlowDefinition<FlowProbeMachine>(
            name: "typed", links: [insert()], call: FlowTypeCheck(Int.self), commitLink: 0, kind: .flow,
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) },
            generation: { model, _ in
                reads.bump()
                return model.epoch
            })
        let actor = FlowProbeActor([flow])
        let task = Task { try await actor.sendAndWait(.beginAny(definition: 0, value: "x"), cancellation: .ignoresCancel) }
        let outcome = await answer(task)
        #expect(outcome.contains("mismatch"), "\(outcome)")
        #expect(reads.count == 0, "the source ran on a value of another type")
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    @Test("PR B r1: a second begin of the stamped definition in the input's step doesn't reuse the input's stamp")
    func secondBeginOfSameDefinitionDoesNotReuseAdmissionStamp() async {
        // The first begin takes the stamp (epoch 0) and its `bump` link moves the epoch, which
        // ends it before its next link; the second begin reads the moved epoch and runs.
        let actor = FlowProbeActor([definition([bump, insert()], commitLink: 1)])
        let task = Task { try await actor.sendAndWait(.beginTwice(definition: 0, value: 7), cancellation: .ignoresCancel) }
        #expect(await answer(task) == ended(0, 1))
        #expect(await actor.committed == [8], "the second begin was compared with the first's stamp")
        #expect(await actor.flows.records.isEmpty)
        await actor.send(.end)
    }
}

/// Whether an input parked within the hang bound (the core's diagnostic opens "park #n").
private func waitForParked(_ actor: FlowProbeActor) async -> Bool {
    await actor.fixture.reach("park #1")
}
