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
        "intake", supersedes: { FlowScope("player \($0)") }, takesHold: "reservation",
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
        decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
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
        "leave", supersedes: { FlowScope("player \($0)") }, takesHold: nil,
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

    init(_ cancellation: CallerCancellation) {
        actor = FlowProbeActor([seamJoin(), seamLeave()], rules: .all, mutations: [])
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
    return FlowHarness.violations(after: model, held: model.reservations) { model in
        Set(model.committed).count == model.committed.count ? nil : "a value committed twice: \(model.committed)"
    }
}

private func interleavings(_ cancellation: CallerCancellation) -> FlowInterleavings<SeamWorld> {
    FlowInterleavings(
        make: { SeamWorld(cancellation) },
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
        violations: { world in await violations(world) })
}

private let f1 = FlowInstanceID(raw: 1)

private typealias Injection = FlowInterleavings<SeamWorld>.Injection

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

private func deadline(_ world: SeamWorld) async throws {
    world.actor.clock.advance(to: 5)
    guard await raceHangBound(world.first) != nil else { throw SeamStall(description: "the deadline never answered the caller") }
}

/// The first join's passages in a case, as "entry verdict" lines.
private func firstJoin(_ found: FlowInterleavings<SeamWorld>.Case?) -> [String] {
    (found?.passages ?? []).filter { $0.instance == f1 }.map { "\($0.entry) \($0.verdict)" }
}

@Suite("#954 step 3c: the seam witness, and interleavings generated at a flow's seams", .timeLimit(.minutes(2)))
struct FlowInterleavingTests {
    // MARK: The witness

    @Test("The witness is bounded: full, it counts a passage instead of keeping it, and a take clears both")
    func witnessIsBounded() {
        var table = FlowTable<FlowProbeMachine>()
        let cap = FlowTable<FlowProbeMachine>.seamWitnessCap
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

    @Test("A begin that passes no seam, and a stage that passes none, are refused: the stages are the engine's seams")
    func stagesAreChecked() async throws {
        let base = interleavings(.ignoresCancel)
        let idle = FlowInterleavings<SeamWorld>(
            make: base.make, begin: base.begin,
            stages: base.stages + [.init("nothing") { _ in }],
            finish: base.finish, witness: base.witness, violations: base.violations)
        await #expect(throws: HarnessFailure.self) { _ = try await idle.run([]) }

        let short = FlowInterleavings<SeamWorld>(
            make: base.make, begin: base.begin,
            stages: [base.stages[0]],
            finish: base.finish, witness: base.witness, violations: base.violations)
        // The result's seam runs in the finish: no stage accounts for it.
        await #expect(throws: HarnessFailure.self) { _ = try await short.run([]) }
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
            ("the release", "superseding begin", ["resume superseded"]),
            ("the result", "superseding begin", ["result superseded"]),
            ("the release", "the other flow", ["resume superseded"]),
            ("the result", "the other flow", ["result superseded"]),
            // Parked on its wait, the wake is the seam; with its request out, the result is.
            ("the release", "cancel flag", ["wake cancelled"]),
            ("the result", "cancel flag", ["result cancelled"]),
            // The end's walk ends the instance in its own step: no seam runs.
            ("the release", "core end", []),
            ("the result", "core end", []),
            // The wait's expiry passes the checks and answers the timeout; the request's
            // abandonment hands the checks its deadline.
            ("the release", "deadline", ["waitExpired pass"]),
            ("the result", "deadline", ["abandonment failure"]),
        ]
        for (stage, injection, passages) in expected {
            #expect(firstJoin(report.find(stage, injection)) == passages, "\(stage) / \(injection)")
        }
    }

    @Test("The seam order's precedence, at each seam: a drain before a cancel, superseded before a cancel, a drain before a deadline")
    func precedencePairsAtEachSeam() async throws {
        let report = try await interleavings(.ignoresCancel).run([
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
        ])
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
        ]
        for (stage, injection, passages) in expected {
            #expect(firstJoin(report.find(stage, injection)) == passages, "\(stage) / \(injection)")
        }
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
        #expect(firstJoin(report.find("the release", "cancel")) == [])
        #expect(firstJoin(report.find("the result", "cancel")) == ["result cancelled"])
    }
}
#endif
