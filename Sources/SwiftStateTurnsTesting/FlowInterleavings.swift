// Sources/SwiftStateTurnsTesting/FlowInterleavings.swift
//
// #954 step 3c (plan `Notes/plans/2026-12-05-chain-api.md` §6): interleavings generated at a
// flow's seams. The engine's debug seam witness says which seams a run passed; this driver
// reruns the flow once per seam and per injection, with the injection's input stepped just
// before the seam's step, and reports what each run left behind.

#if DEBUG
import SwiftStateTurns

/// Runs a flow once per seam and per injection (plan §6).
///
/// A seam is where the engine runs its seam checks: the start of the step a resume, a timer, a
/// result, an input turn, a wake or an abandonment comes in. A test can't run code inside a
/// step, and production can't either: an input lands between steps. So "at a seam" means the
/// injection's step runs after the flow has parked before that seam and before the step that
/// carries the seam.
///
/// The test describes the flow's run as stages. Each stage causes one such step (it releases a
/// key, opens a worker's gate, advances the clock) and returns when the step has run. The
/// driver doesn't trust the list: its first pass runs the stages with no injection and reads the
/// engine's seam witness after each, and a stage that passed no seam, or a seam no stage
/// accounts for, fails the run. The stages are therefore the engine's seams, not a copy.
///
/// A stage runs after an injection too, when the flow may already have ended: it must cause its
/// step only if there is something to cause (a gate that is open to be opened), and never wait
/// for an event that can't come.
///
/// Debug builds only: the witness is a debug build's.
package struct FlowInterleavings<World> {
    /// One step of the flow's run that passes a seam.
    package struct Stage {
        package let name: String
        package let run: (World) async throws -> Void

        package init(_ name: String, _ run: @escaping (World) async throws -> Void) {
            self.name = name
            self.run = run
        }
    }

    /// What is stepped just before a seam's step: a drain, a superseding begin, a cancel, the
    /// scope's other flow, the core's end, a deadline.
    package struct Injection {
        package let name: String
        package let inject: (World) async throws -> Void

        package init(_ name: String, _ inject: @escaping (World) async throws -> Void) {
            self.name = name
            self.inject = inject
        }
    }

    /// One run: the injection stepped before `stage`'s step.
    package struct Case: Sendable {
        package let stage: String
        package let injection: String
        /// The seams the run passed from the injection on, in order. Empty when the
        /// injection's own step ended the instance (the core's end), so no seam ran.
        package let passages: [FlowSeamPassage]
        /// What the run left behind (`FlowHarness.violations`, as the test reads it).
        package let violations: [String]

        /// "stage / injection", for a failure's message.
        package var label: String { "\(stage) / \(injection)" }
    }

    /// The result of `run`.
    package struct Report: Sendable {
        /// The seams each stage passed with no injection, in the stages' order.
        package let seams: [(stage: String, passages: [FlowSeamPassage])]
        /// One case per stage and injection, stages outermost.
        package let cases: [Case]

        package func find(_ stage: String, _ injection: String) -> Case? {
            cases.first { $0.stage == stage && $0.injection == injection }
        }
    }

    /// A fresh world: a core with the flow's definitions and nothing begun.
    package let make: () async throws -> World
    /// Begins the flow and returns when it is parked before its first seam.
    package let begin: (World) async throws -> Void
    package let stages: [Stage]
    /// Runs what is left to its end: lets every worker return and waits for the core to rest.
    /// It doesn't end the land, so an instance left parked shows as a violation.
    package let finish: (World) async throws -> Void
    /// Takes the engine's seam witness (`FlowTable.takeSeamWitness`).
    package let witness: (World) async -> (passages: [FlowSeamPassage], dropped: Int)
    /// The invariants after a run (`FlowHarness.violations` on the world's model).
    package let violations: (World) async -> [String]

    package init(
        make: @escaping () async throws -> World,
        begin: @escaping (World) async throws -> Void,
        stages: [Stage],
        finish: @escaping (World) async throws -> Void,
        witness: @escaping (World) async -> (passages: [FlowSeamPassage], dropped: Int),
        violations: @escaping (World) async -> [String]
    ) {
        self.make = make
        self.begin = begin
        self.stages = stages
        self.finish = finish
        self.witness = witness
        self.violations = violations
    }

    /// The first pass, then one run per stage and injection. Throws `HarnessFailure` when the
    /// stages aren't the flow's seams, when the run with no injection leaves a violation, or
    /// when a witness overflowed. A case's own violations are reported, not thrown: the test
    /// reads them.
    package func run(_ injections: [Injection]) async throws -> Report {
        let seams = try await baseline()
        var cases: [Case] = []
        for (index, stage) in stages.enumerated() {
            for injection in injections {
                let world = try await make()
                try await begin(world)
                for earlier in stages[..<index] { try await earlier.run(world) }
                _ = try await take(world, "\(stage.name) / \(injection.name): before the injection")
                try await injection.inject(world)
                for later in stages[index...] { try await later.run(world) }
                try await finish(world)
                let passages = try await take(world, "\(stage.name) / \(injection.name)")
                cases.append(Case(stage: stage.name, injection: injection.name, passages: passages,
                                  violations: await violations(world)))
            }
        }
        return Report(seams: seams, cases: cases)
    }

    /// The run with no injection: each stage passes at least one seam, nothing passes one
    /// outside a stage, and the run leaves no violation.
    private func baseline() async throws -> [(stage: String, passages: [FlowSeamPassage])] {
        let world = try await make()
        try await begin(world)
        let before = try await take(world, "the begin")
        guard before.isEmpty else {
            throw HarnessFailure("the begin passed \(before.count) seam(s) before the first stage: \(before); begin must stop at the first park")
        }
        var seams: [(stage: String, passages: [FlowSeamPassage])] = []
        for stage in stages {
            try await stage.run(world)
            let passed = try await take(world, "stage \(stage.name)")
            guard !passed.isEmpty else {
                throw HarnessFailure("stage \(stage.name) passed no seam: it isn't a step of the flow, or it returned before its step ran")
            }
            seams.append((stage.name, passed))
        }
        try await finish(world)
        let after = try await take(world, "the finish")
        guard after.isEmpty else {
            throw HarnessFailure("the flow passed \(after.count) seam(s) no stage accounts for: \(after)")
        }
        let left = await violations(world)
        guard left.isEmpty else {
            throw HarnessFailure("the run with no injection left: \(left)")
        }
        return seams
    }

    private func take(_ world: World, _ point: String) async throws -> [FlowSeamPassage] {
        let taken = await witness(world)
        guard taken.dropped == 0 else {
            throw HarnessFailure("\(point): the seam witness dropped \(taken.dropped) passage(s); drain it more often")
        }
        return taken.passages
    }
}
#endif
