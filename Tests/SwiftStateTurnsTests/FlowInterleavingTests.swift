#if DEBUG
import Foundation
// `@testable`: the cases name instances (`FlowInstanceID`) and fill a table's witness.
@testable import SwiftStateTurns
import SwiftStateTurnsTesting
import Testing

// #954 step 3c (plan §6): the seam witness, and the interleavings the driver generates from it.
// Debug builds only: the witness is a debug build's, and a release build has neither it nor
// the driver.

// MARK: - The flow

/// The join's shape on hand-built links: intake (a reservation, the player's scope), the
/// takeover gate (a wait on "leave", five seconds), the commit link (a request, five seconds).
private func seamJoin() -> FlowDefinition<FlowProbeMachine> {
    let intake: FlowLink<FlowProbeMachine> = .validate(
        "intake", supersedes: { FlowScope("player \($0)") }, acquires: "reservation",
        decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
            model.reservations += 1
            return value
        }))
    let takeover: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
        wake.isFirst ? .wait("leave", timeout: .seconds(5)) : .open(value)
    }
    let join: FlowLink<FlowProbeMachine> = .prepare(
        "join", deadline: .seconds(5), runsIn: .completion,
        prepare: { _, value in ProbeRequest(gate: "g", value: value as! Int) },
        run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
            model.committed.append(value as! Int)
            return value
        }))
    return FlowDefinition(
        name: "join", links: [intake, takeover, join], commitLink: 2, kind: .flow,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) })
}

/// The scope's other flow (a leave during a join): one link that claims the player's scope and
/// ends in its begin's step.
private func seamLeave() -> FlowDefinition<FlowProbeMachine> {
    let leave: FlowLink<FlowProbeMachine> = .validate(
        "leave", supersedes: { FlowScope("player \($0)") }, acquires: nil,
        decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
    return FlowDefinition(
        name: "leave", links: [leave], commitLink: 0, kind: .flow,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) })
}

// MARK: - The world

/// One run's world: the probe's actor and the first join's call.
private final class SeamWorld: @unchecked Sendable {
    let actor: FlowProbeActor
    let cancellation: CallerCancellation
    private let lock = NSLock()
    private var calls: [Task<Int, any Error>] = []

    init(_ cancellation: CallerCancellation, rules: FlowRules = .all) {
        actor = FlowProbeActor([seamJoin(), seamLeave()], rules: rules, mutations: [])
        self.cancellation = cancellation
    }

    @discardableResult
    func call(_ value: Int, definition: Int = 0) -> Task<Int, any Error> {
        let actor = actor
        let cancellation = cancellation
        let task = Task { try await actor.sendAndWait(.begin(definition: definition, value: value), cancellation: cancellation) }
        lock.withLock { calls.append(task) }
        return task
    }

    var first: Task<Int, any Error> { lock.withLock { calls[0] } }
    var allCalls: [Task<Int, any Error>] { lock.withLock { calls } }
}

private struct SeamStall: Error, CustomStringConvertible {
    let description: String
}

/// Waits for `name`, or throws: a stage that can't reach its step fails the run with its name.
private func reach(_ world: SeamWorld, _ name: String) async throws {
    guard await world.actor.fixture.reach(name) else { throw SeamStall(description: "\"\(name)\" never opened") }
}

/// A count read in the same segment as the table, so no step runs between the two reads.
private func read<T: Sendable>(_ world: SeamWorld, _ event: String, _ body: @Sendable (borrowing FlowProbeMachine) -> T) async -> (T, Int) {
    let fixture = world.actor.fixture
    return await world.actor.read { model in (body(model), fixture.count(of: event)) }
}

/// Releases "leave" when an instance waits on it, and returns when every resume has stepped.
private func releaseLeave(_ world: SeamWorld) async throws {
    let (waiting, resumed) = await read(world, "resumed") { model in model.flows.records.values.filter { $0.waitKey == "leave" }.count }
    guard waiting > 0 else { return }
    await world.actor.send(.release("leave"))
    try await reach(world, "resumed #\(resumed + waiting)")
}

/// Lets the join's worker return when a request is in flight, and returns when its result
/// has stepped.
private func openJoin(_ world: SeamWorld) async throws {
    let (inFlight, results) = await read(world, "result") { model in model.flows.inFlight.count }
    guard inFlight > 0 else { return }
    try await reach(world, "at g")
    world.actor.fixture.open("g")
    try await reach(world, "result #\(results + inFlight)")
}

/// Runs what is left to its end without ending the land: every parked instance is released,
/// every worker returns, every late result steps, and every call is answered.
private func finish(_ world: SeamWorld) async throws {
    for _ in 0..<4 {
        // "g" stays open: a worker that reaches it later passes.
        world.actor.fixture.open("g")
        let actor = world.actor
        guard await settled(Task { await actor.waitForQuiescence(.requests) }) else { throw SeamStall(description: "the requests never closed") }
        let (retiring, late) = await read(world, "late") { model in model.flows.retiring.count }
        if retiring > 0 { try await reach(world, "late #\(late + retiring)") }
        let waiting = await world.actor.read { model in model.flows.records.values.filter { $0.waitKey == "leave" }.count }
        if waiting == 0 { break }
        try await releaseLeave(world)
    }
    for call in world.allCalls {
        guard await raceHangBound(call) != nil else { throw SeamStall(description: "a call was never answered") }
    }
}

private func violations(_ world: SeamWorld) async -> [String] {
    let model = await world.actor.read { copy $0 }
    return FlowHarness.violations(after: model, unreleased: model.reservations) { model in
        Set(model.committed).count == model.committed.count ? nil : "a value committed twice: \(model.committed)"
    }
}

private func interleavings(_ cancellation: CallerCancellation, rules: FlowRules = .all) -> FlowInterleavings<SeamWorld> {
    FlowInterleavings(
        make: { SeamWorld(cancellation, rules: rules) },
        begin: { world in
            world.call(7)
            try await reach(world, "barrier wait #1")
        },
        stages: [
            .init("the release") { world in try await releaseLeave(world) },
            .init("the result") { world in try await openJoin(world) },
        ],
        finish: { world in try await finish(world) },
        witness: { world in await world.actor.takeSeamWitness() },
        violations: { world in await violations(world) },
        close: { world in await world.actor.send(.end) })
}

/// `base` with some of its parts replaced, for the cases about the driver's refusals.
private func variant(
    of base: FlowInterleavings<SeamWorld>,
    begin: ((SeamWorld) async throws -> Void)? = nil,
    stages: [FlowInterleavings<SeamWorld>.Stage]? = nil,
    witness: ((SeamWorld) async -> (passages: [FlowSeamPassage], dropped: Int))? = nil,
    violations: ((SeamWorld) async -> [String])? = nil
) -> FlowInterleavings<SeamWorld> {
    FlowInterleavings(
        make: base.make, begin: begin ?? base.begin, stages: stages ?? base.stages, finish: base.finish,
        witness: witness ?? base.witness, violations: violations ?? base.violations, close: base.close)
}

/// The driver's refusal for `run`, as text; "no refusal" when it returned.
private func refusal(_ driver: FlowInterleavings<SeamWorld>, _ injections: [FlowInterleavings<SeamWorld>.Injection] = []) async -> String {
    do {
        _ = try await driver.run(injections)
        return "no refusal"
    } catch let failure as HarnessFailure {
        return failure.description
    } catch {
        return "another error: \(error)"
    }
}

/// A count a `@Sendable` closure bumps.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

private let f1 = FlowInstanceID(raw: 1)

private func drain(_ world: SeamWorld) async { await world.actor.send(.drain) }

private func supersede(_ world: SeamWorld) async throws {
    world.call(7)
    try await reach(world, "barrier wait #2")
}

/// Sets the first join's caller's flag. Its wake is sent too, as the caller's cancel does.
private func cancelByFlag(_ world: SeamWorld) async throws {
    let caller = await world.actor.flows.records[f1]?.caller
    guard let caller else { throw SeamStall(description: "f1 has no caller on record") }
    world.actor.board.cancel(caller)
    await world.actor.send(.wake(caller))
}

/// Sets the first join's caller's flag and sends no wake: the next seam reads it.
private func flagOnly(_ world: SeamWorld) async throws {
    let caller = await world.actor.flows.records[f1]?.caller
    guard let caller else { throw SeamStall(description: "f1 has no caller on record") }
    world.actor.board.cancel(caller)
}

private func deadline(_ world: SeamWorld) async throws {
    world.actor.clock.advance(to: 5)
    guard await raceHangBound(world.first) != nil else { throw SeamStall(description: "the deadline never answered the caller") }
}

/// The first join's passages in a case, as "entry verdict" lines.
private func firstJoin(_ found: FlowInterleavings<SeamWorld>.Case) -> [String] {
    found.passages.filter { $0.instance == f1 }.map { "\($0.entry) \($0.verdict)" }
}

@Suite("#954 step 3c: the seam witness, and interleavings generated at a flow's seams", .timeLimit(.minutes(2)))
struct FlowInterleavingTests {
    // MARK: The witness

    @Test("The witness is bounded: full, it counts a passage instead of keeping it, and a take clears both")
    func witnessIsBounded() {
        var table = FlowTable<FlowProbeMachine>()
        let cap = FlowTable<FlowProbeMachine>.seamWitnessCap
        #expect(cap == 256)
        for link in 0..<(cap + 3) {
            table.noteSeam(FlowSeamPassage(instance: f1, link: link, entry: .resume, verdict: .pass))
        }
        #expect(table.seamWitness.count == cap)
        #expect(table.seamWitnessDropped == 3)
        let taken = table.takeSeamWitness()
        #expect(taken.passages.count == cap)
        #expect(taken.passages.last?.link == cap - 1, "the passages kept are the first ones")
        #expect(taken.dropped == 3)
        #expect(table.seamWitness.isEmpty)
        #expect(table.seamWitnessDropped == 0)
    }

    @Test("A run's seams, as the engine passed them: the resume at the gate, then the result at the commit link")
    func aRunsSeams() async throws {
        let report = try await interleavings(.ignoresCancel).run([])
        #expect(report.seams.map(\.stage) == ["the release", "the result"])
        #expect(report.seams.map(\.passages) == [
            [FlowSeamPassage(instance: f1, link: 1, entry: .resume, verdict: .pass)],
            [FlowSeamPassage(instance: f1, link: 2, entry: .result, verdict: .pass)],
        ])
    }

    @Test("Each of the driver's refusals, by its message: the stages are the engine's seams, and every run is the same up to its injection")
    func theDriversRefusals() async {
        let base = interleavings(.ignoresCancel)
        let release = FlowSeamPassage(instance: f1, link: 1, entry: .resume, verdict: .pass)

        // A begin that runs on through the first seam.
        let eager = variant(of: base, begin: { world in
            try await base.begin(world)
            try await base.stages[0].run(world)
        })
        #expect(await refusal(eager).hasPrefix("the begin passed 1 seam(s) before the first stage: \([release])"))

        // A stage that causes no step of the flow.
        let idle = variant(of: base, stages: base.stages + [.init("nothing") { _ in }])
        #expect(await refusal(idle).hasPrefix("stage nothing passed no seam"))

        // One stage for both steps: an injection would land before the first seam only.
        let wide = variant(of: base, stages: [.init("both") { world in
            try await base.stages[0].run(world)
            try await base.stages[1].run(world)
        }])
        #expect(await refusal(wide).hasPrefix("stage both passed 2 seams"))

        // The result's seam runs in the finish: no stage accounts for it.
        let short = variant(of: base, stages: [base.stages[0]])
        #expect(await refusal(short).hasPrefix("the flow passed 1 seam(s) no stage accounts for"))

        // The run with no injection leaves something behind.
        let leaky = variant(of: base, violations: { _ in ["1 acquire(s) not released"] })
        #expect(await refusal(leaky) == "the run with no injection left: [\"1 acquire(s) not released\"]")

        // A witness that overflowed.
        let dropping = variant(of: base, witness: { world in
            let taken = await base.witness(world)
            return (taken.passages, 2)
        })
        #expect(await refusal(dropping) == "the begin: the seam witness dropped 2 passage(s); drain it more often")

        // A later run that passed another seam before its injection than the first pass did.
        // The first pass takes the witness four times (the begin, two stages, the finish); the
        // fifth take is the first case's, before its injection, where nothing has passed yet.
        let takes = Calls()
        let drifting = variant(of: base, witness: { world in
            let taken = await base.witness(world)
            return takes.next() == 5 ? (taken.passages + [release], taken.dropped) : taken
        })
        let drifted = await refusal(drifting, [.init("nothing") { _ in }])
        #expect(drifted.hasPrefix("the release / nothing: before the injection the run passed \([release]), and the run with no injection passed []"), "\(drifted)")
    }

    @Test("Each way a step comes to its seam is recorded: a timer, a result and the input turn that takes it, and a wait that came back expired")
    func everyEntryIsWitnessed() async throws {
        let exits = seamJoin()
        func flow(_ links: [FlowLink<FlowProbeMachine>], commitLink: Int) -> FlowDefinition<FlowProbeMachine> {
            FlowDefinition(name: "entries", links: links, commitLink: commitLink, kind: .flow,
                           onDrain: exits.onDrain, onSuperseded: exits.onSuperseded, onCancelled: exits.onCancelled, onFailure: exits.onFailure)
        }
        let write: FlowLink<FlowProbeMachine> = .apply("write") { model, value in
            model.committed.append(value as! Int)
            return value
        }
        func ask(_ runsIn: FlowRunsIn) -> FlowLink<FlowProbeMachine> {
            .prepare("ask", deadline: nil, runsIn: runsIn,
                     prepare: { _, value in ProbeRequest(gate: "g", value: value as! Int) },
                     run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        }
        func answered(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
            Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
        }

        // An `.after` link's timer.
        let timed = FlowProbeActor([flow([.after("pause", delay: .seconds(5)), write], commitLink: 1)], rules: .all, mutations: [])
        let pause = answered(timed, 7)
        try #require(await timed.fixture.reach("begun #1"))
        #expect(await timed.takeSeamWitness().passages == [])
        timed.clock.advance(to: 5)
        #expect(await raceHangBound(pause).map(outcome) == "success 7")
        #expect(await timed.takeSeamWitness().passages == [FlowSeamPassage(instance: f1, link: 0, entry: .timer, verdict: .pass)])
        await timed.send(.end)

        // A result that waits for the land's input turn: the result's seam, then the turn's.
        let turned = FlowProbeActor([flow([ask(.inputTurn)], commitLink: 0)], rules: .all, mutations: [])
        let asked = answered(turned, 7)
        try #require(await turned.fixture.reach("at g"))
        turned.fixture.open("g")
        try #require(await settled(Task { await turned.waitForQuiescence(.requests) }))
        await turned.send(.tick)
        #expect(await raceHangBound(asked).map(outcome) == "success 7")
        #expect(await turned.takeSeamWitness().passages == [
            FlowSeamPassage(instance: f1, link: 0, entry: .result, verdict: .pass),
            FlowSeamPassage(instance: f1, link: 0, entry: .inputTurn, verdict: .pass),
        ])
        await turned.send(.end)

        // A wait whose budget is spent when it is filed: its resume finds it expired, and the
        // seam is handed the timeout.
        let gate: FlowLink<FlowProbeMachine> = .gate("gate", maxRuns: 2) { _, value, wake in
            wake.isFirst ? .wait("leave", timeout: .zero) : .open(value)
        }
        let expired = FlowProbeActor([flow([gate, write], commitLink: 1)], rules: .all, mutations: [])
        let waited = answered(expired, 7)
        #expect(await raceHangBound(waited).map(outcome) == "\(FlowError.deadline(link: 0))")
        #expect(await expired.takeSeamWitness().passages == [FlowSeamPassage(instance: f1, link: 0, entry: .waitExpired, verdict: .failure)])
        await expired.send(.end)
    }

    // MARK: The interleavings

    @Test("At each seam: a drain, a superseding begin, the scope's other flow, a cancel by the flag, the core's end and a deadline leave no violation, and the seam answers each")
    func eachInjectionAtEachSeam() async throws {
        let report = try await interleavings(.ignoresCancel).run([
            .init("drain") { world in await drain(world) },
            .init("superseding begin") { world in try await supersede(world) },
            .init("the other flow") { world in
                let leave = world.call(7, definition: 1)
                guard await raceHangBound(leave) != nil else { throw SeamStall(description: "the leave was never answered") }
            },
            .init("cancel flag") { world in try await cancelByFlag(world) },
            .init("core end") { world in await world.actor.send(.end) },
            .init("deadline") { world in try await deadline(world) },
        ])
        #expect(report.cases.count == 12)
        for found in report.cases {
            #expect(found.violations == [], "\(found.label)")
        }
        // What the first join's seam answered in each case.
        let expected: [(String, String, [String])] = [
            ("the release", "drain", ["resume drain"]),
            ("the result", "drain", ["result drain"]),
            // Q-5b-1 (B): the claiming step ends the older instance by the supersede walk: no
            // seam runs. The seam's own superseded answer is pinned with the walk off below.
            ("the release", "superseding begin", []),
            ("the result", "superseding begin", []),
            ("the release", "the other flow", []),
            ("the result", "the other flow", []),
            // Parked on its wait, the wake is the seam; with its request out, the result is.
            ("the release", "cancel flag", ["wake cancelled"]),
            ("the result", "cancel flag", ["result cancelled"]),
            // The end's walk ends the instance in its own step: no seam runs.
            ("the release", "core end", []),
            ("the result", "core end", []),
            // Each hands the checks its timeout: the wait's expiry, and the request's abandonment.
            ("the release", "deadline", ["waitExpired failure"]),
            ("the result", "deadline", ["abandonment failure"]),
        ]
        for (stage, injection, passages) in expected {
            #expect(firstJoin(try #require(report.find(stage, injection))) == passages, "\(stage) / \(injection)")
        }
    }

    @Test("The seam order's precedence, at each seam: a drain before a cancel, before superseded and before a deadline; superseded before a cancel; a cancel before a deadline")
    func precedencePairsAtEachSeam() async throws {
        // The walk off: with it on, a superseded instance ends at the claim and no seam reads the
        // fence. Check 3 stays in every build (the walk's backstop), so its order is pinned here.
        let report = try await interleavings(.ignoresCancel, rules: FlowRules.all.subtracting(.supersedeWalk)).run([
            .init("drain, cancel") { world in
                await drain(world)
                try await cancelByFlag(world)
            },
            .init("superseded, cancel") { world in
                try await supersede(world)
                try await cancelByFlag(world)
            },
            .init("drain, deadline") { world in
                await drain(world)
                try await deadline(world)
            },
            .init("superseded, drain") { world in
                try await supersede(world)
                await drain(world)
            },
            // The flag alone, with no wake: the deadline's step is the seam that reads it.
            .init("cancel, deadline") { world in
                try await flagOnly(world)
                try await deadline(world)
            },
        ])
        #expect(report.cases.count == 10)
        for found in report.cases {
            #expect(found.violations == [], "\(found.label)")
        }
        let expected: [(String, String, [String])] = [
            ("the release", "drain, cancel", ["wake drain"]),
            ("the result", "drain, cancel", ["result drain"]),
            ("the release", "superseded, cancel", ["wake superseded"]),
            ("the result", "superseded, cancel", ["result superseded"]),
            ("the release", "drain, deadline", ["waitExpired drain"]),
            ("the result", "drain, deadline", ["abandonment drain"]),
            ("the release", "superseded, drain", ["resume drain"]),
            ("the result", "superseded, drain", ["result drain"]),
            ("the release", "cancel, deadline", ["waitExpired cancelled"]),
            ("the result", "cancel, deadline", ["abandonment cancelled"]),
        ]
        for (stage, injection, passages) in expected {
            #expect(firstJoin(try #require(report.find(stage, injection))) == passages, "\(stage) / \(injection)")
        }
    }

    @Test("A .cancelsCall caller's cancel around the resume: its hop before the resume's step, and after it, both end the flow cancelled at the resume's seam")
    func aRawCancelsHopBeforeAndAfterTheResume() async throws {
        /// Whether the first join still waits on "leave": the two orders exist at the release's
        /// seam only. At the result's seam each is a plain cancel.
        @Sendable func parked(_ world: SeamWorld) async -> Bool {
            await world.actor.flows.records[f1]?.waitKey == "leave"
        }
        @Sendable func cancelAndAnswer(_ world: SeamWorld) async throws {
            world.first.cancel()
            guard await raceHangBound(world.first) != nil else { throw SeamStall(description: "the cancel never answered the caller") }
        }
        let report = try await interleavings(.cancelsCall).run([
            // The release steps with the instance's key held, so its resume queues; the cancel's
            // hop answers the caller; then the key is let go and the resume steps.
            .init("hop before the resume") { world in
                guard await parked(world) else { return try await cancelAndAnswer(world) }
                await world.actor.send(.releaseHeld("leave", gate: "hold"))
                try await reach(world, "at hold")
                try await cancelAndAnswer(world)
                world.actor.fixture.open("hold")
                try await reach(world, "resumed #1")
                // The hop answered the caller before the resume: its flag was cleared.
                #expect(!world.actor.fixture.isOpen("resume with cancel flag #1"), "the hop must have cleared the flag before the resume")
            },
            // The flush between the release's step and the resume's cancels the caller: the
            // resume steps before the cancel's hop.
            .init("hop after the resume") { world in
                guard await parked(world) else { return try await cancelAndAnswer(world) }
                await world.actor.cancel(onNextFlush: world.first)
                try await releaseLeave(world)
                // The resume stepped before the hop: it saw the caller's flag.
                #expect(world.actor.fixture.isOpen("resume with cancel flag #1"), "the resume must still see the flag before the hop")
            },
        ])
        #expect(report.cases.count == 4)
        for found in report.cases {
            #expect(found.violations == [], "\(found.label)")
        }
        #expect(firstJoin(try #require(report.find("the release", "hop before the resume"))) == ["resume cancelled"])
        #expect(firstJoin(try #require(report.find("the release", "hop after the resume"))) == ["resume cancelled"])
        #expect(firstJoin(try #require(report.find("the result", "hop before the resume"))) == ["result cancelled"])
        #expect(firstJoin(try #require(report.find("the result", "hop after the resume"))) == ["result cancelled"])
    }

    @Test("At each seam: a .cancelsCall caller's cancel leaves no violation; with its request out, the result's seam reads it live")
    func aRawCancelAtEachSeam() async throws {
        let report = try await interleavings(.cancelsCall).run([
            .init("cancel") { world in
                world.first.cancel()
                guard await raceHangBound(world.first) != nil else { throw SeamStall(description: "the cancel never answered the caller") }
            },
        ])
        for found in report.cases {
            #expect(found.violations == [], "\(found.label)")
        }
        // Parked on its wait, the core withdraws it and the hook ends the instance: no seam.
        #expect(report.cases.count == 2)
        #expect(firstJoin(try #require(report.find("the release", "cancel"))) == [])
        #expect(firstJoin(try #require(report.find("the result", "cancel"))) == ["result cancelled"])
    }
}
#endif
