// Sources/SwiftStateTurnsTesting/FlowHarness.swift
//
// #954 step 3c (plan `Notes/plans/2026-12-05-chain-api.md` §6): test support for flows. One link
// run by name against a given model, with no actor, no core and no hold; and the invariants a
// flow host's model must satisfy after a run.

import SwiftStateTurns

/// Test support for flows on the engine (`FlowHost`).
package enum FlowHarness {
    /// What one link did when it ran.
    /// A step round's outcome (#1637).
    package typealias StepRound<M: FlowHost> = FlowStepSummary<M>

    package enum LinkOutcome<M: FlowHost> {
        /// The link handed this value on: an `apply`, an accepted `validate` or `prepare`
        /// decision, a gate that opened. The model it returned with holds the link's writes.
        case next(any FlowValue)
        /// The link's `validate` refused: the flow's `onFailure` would get this error. Nothing
        /// was written.
        case refused(any Error)
        /// A gate parked its caller on this key.
        case wait(M.BarrierKey, timeout: Duration?)
        /// A gate parked its caller on this key until this instant (`.wait(_:until:)`).
        case waitUntil(M.BarrierKey, until: TurnInstant)
        /// A `.prepare` link, or a gate, filed a request with this ask. Run the link again with
        /// `ctx: .result(value)` for the step its result comes in.
        case request(any FlowValue, deadline: Duration?)
        /// An `.after` link's delay, or a gate's deferred re-check.
        case after(Duration)
        /// The value isn't the type the link declares for it. Three places, and the engine
        /// answers two of them:
        /// - the first link's carried value against what the flow begins with (`link: 0`): the
        ///   engine's answer at the begin, `FlowError.mismatch`, whatever kind the link is;
        /// - a request's result against what a `.prepare` link or a gate resolves: the engine's
        ///   answer in the result's step;
        /// - a later typed `validate` link's carried value: the harness's own answer. The
        ///   engine traps there (the builder checked the chain, so only a test can hand it
        ///   one); a test gets this line instead of losing its process.
        case mismatch(FlowError)
        /// A step link's round (#1637): what it returned, its answer and its owed effects. The
        /// model it returned with holds the round's writes.
        case stepped(StepRound<M>)
    }

    /// One link's run: what it did, the model after it, and what the engine would record for
    /// the link when its step commits.
    package struct LinkRun<M: FlowHost> {
        package let outcome: LinkOutcome<M>
        /// The model after the link: `model` with the link's writes, or `model` unchanged when
        /// the link only read.
        package let model: M
        /// The scope a `.validate` link claims from its input (`supersedes:`), if it has one and
        /// the link accepted: a refused link claims nothing (#1182).
        /// The harness reports it; only the engine applies it (the fence is the table's).
        package let claims: FlowScope?
        /// What a `.validate` link's apply acquires (`acquires:`), when the link was accepted.
        package let acquires: String?
        /// The host's frame after the link (plan §7.5): the frame the caller passed, with the
        /// link's writes. `FlowNoFrame()` for a frameless host.
        package let frame: M.Frame
    }

    /// Runs the link named `link` of `flow` once, synchronously, against `model`, as the engine
    /// runs it inside a step, and returns what it did and the model after it. No actor, no
    /// core, no instance and no hold: only the link's own closures run, so nothing is filed,
    /// armed, queued or answered, and no seam check runs before it.
    ///
    /// `carried` is the value the previous link handed on (for the first link, what the flow
    /// begins with). `ctx` is why the link runs:
    /// - `.first` (the default): its first run. A `.prepare` link returns its request; a gate
    ///   runs for the first time.
    /// - `.result(value)`: its request's result. A `.prepare` link runs its `validate` and
    ///   `apply` on it; a gate's body gets it as its wake.
    /// - `.released`, `.timer`: a gate's wake. Other links ignore them.
    ///
    /// A `carried` of another type than the link takes: `.mismatch` for the first link (the
    /// engine's answer at the begin) and for a typed `validate` link (the harness's own, where
    /// the engine traps); a typed `apply` or gate past the first link traps, as in the engine.
    ///
    /// A name no link has, or one that two links share, is fatal: a lowered definition's names
    /// aren't checked to be distinct, and running the first of two would run the wrong link.
    package static func run<M: FlowHost>(
        _ flow: FlowDefinition<M>, link name: String, model: M, carried: any FlowValue, ctx: FlowGateWake = .first
    ) -> LinkRun<M> where M.Frame == FlowNoFrame {
        run(flow, link: name, model: model, frame: FlowNoFrame(), carried: carried, ctx: ctx)
    }

    /// `run(_:link:model:carried:ctx:)` for a host with a frame (plan §7.5): the link's closures
    /// get `frame`, `borrowing` before the decision and `inout` in `apply`, and the run returns
    /// it with the link's writes (`LinkRun.frame`).
    package static func run<M: FlowHost>(
        _ flow: FlowDefinition<M>, link name: String, model: M, frame: M.Frame, carried: any FlowValue, ctx: FlowGateWake = .first
    ) -> LinkRun<M> {
        let named = flow.links.indices.filter { flow.links[$0].name == name }
        guard let index = named.first else {
            fatalError("FlowHarness: flow \(flow.name) has no link named \(name); its links are \(flow.links.map(\.name))")
        }
        guard named.count == 1 else {
            fatalError("FlowHarness: flow \(flow.name) has \(named.count) links named \(name) (at \(named)); name the link by its phase")
        }
        return run(flow, at: index, model: model, frame: frame, carried: carried, ctx: ctx)
    }

    /// The link at `index`, run once (`run(_:link:model:carried:ctx:)`).
    private static func run<M: FlowHost>(
        _ flow: FlowDefinition<M>, at index: Int, model: M, frame: M.Frame, carried: any FlowValue, ctx: FlowGateWake
    ) -> LinkRun<M> {
        let link = flow.links[index]
        var model = model
        var frame = frame
        func done(_ outcome: LinkOutcome<M>, claims: FlowScope? = nil, acquires: String? = nil) -> LinkRun<M> {
            LinkRun(outcome: outcome, model: model, claims: claims, acquires: acquires, frame: frame)
        }
        // The harness answers with the next value; what a commit link owes (#546 B3-1c) is the
        // engine's to stage and commit, and no part of the link's answer here.
        func decided(_ result: Result<FlowApplied<M>, any Error>, claims: FlowScope? = nil, hold: String? = nil) -> LinkRun<M> {
            switch result {
            case .success(let applied): done(.next(applied.value), claims: claims, acquires: hold)
            case .failure(let error): done(.refused(error))
            }
        }
        // The engine checks what a flow begins with against its declaration, before any link.
        if index == 0, let wrong = flow.call?.mismatch(carried, link: 0) { return done(.mismatch(wrong)) }
        switch link {
        case .apply(_, let apply):
            return done(.next(apply(&model, &frame, carried).value))
        case .validate(_, let supersedes, let acquires, let decision):
            // The harness's own answer past the first link: the engine traps on this value.
            if let wrong = decision.input?.mismatch(carried, link: index) { return done(.mismatch(wrong)) }
            // The scope comes from the link's input; the engine claims it only when the link
            // accepts (#1182), so a refusal claims nothing.
            let claims = supersedes?(carried)
            return decided(decision.run(&model, &frame, carried), claims: claims, hold: acquires)
        case .prepare(_, let deadline, _, let files, _, let decision):
            // The harness reports the filed ask; a payload (#1321) is the worker's input and no
            // part of the link's answer, so it isn't kept.
            guard case .result(let resolved) = ctx else {
                // A link that passes on (#1417) answers as a gate's `.open` does: the next link's input.
                switch files(model, frame, carried) {
                case .request(let ask, _): return done(.request(ask, deadline: deadline))
                case .passOn(let value): return done(.next(value))
                case .resolved(let value):
                    // #1424: known in the turn; the link's decision runs on it, as on a result.
                    if let wrong = decision.input?.mismatch(value, link: index) { return done(.mismatch(wrong)) }
                    return decided(decision.run(&model, &frame, value))
                }
            }
            if let wrong = decision.input?.mismatch(resolved, link: index) { return done(.mismatch(wrong)) }
            return decided(decision.run(&model, &frame, resolved))
        case .gate(_, _, let resolves, _, let body):
            if case .result(let resolved) = ctx, let wrong = resolves?.mismatch(resolved, link: index) { return done(.mismatch(wrong)) }
            switch body(model, frame, carried, ctx) {
            case .open(let value): return done(.next(value))
            case .wait(let key, let timeout): return done(.wait(key, timeout: timeout))
            case .waitUntil(let key, let instant): return done(.waitUntil(key, until: instant))
            case .request(let request, let deadline): return done(.request(request, deadline: deadline))
            case .after(let delay): return done(.after(delay))
            }
        case .after(_, let delay):
            return done(.after(delay))
        case .step(_, _, let resolves, _, _, let body):
            if case .result(let resolved) = ctx, let wrong = resolves?.mismatch(resolved, link: index) { return done(.mismatch(wrong)) }
            // A switch statement, not a switch expression: an asserts compiler crashes in the
            // MoveOnlyChecker on the expression form of this noncopyable enum (#1660).
            let wake: FlowStepWake<any FlowValue, any FlowValue>
            switch ctx {
            case .first: wake = .first(payload: .empty)
            case .released: wake = .released
            case .result(let value): wake = .result(value, payload: .empty)
            case .timer: wake = .timer
            }
            return done(.stepped(body(&model, &frame, FlowStep(harnessCall: carried), wake, .harness()).summary()))
        }
    }

    /// `run(_:link:model:carried:ctx:)` for a typed flow, the link named by its label:
    /// `FlowHarness.run(join, "intake", model: model, carried: 7)`.
    ///
    /// The link is the one its label names: a typed flow's labels are unique (`end()` checks).
    /// A label the flow doesn't have is fatal, naming the flow's links.
    package static func run<M: FlowHost, Origin, Call>(
        _ flow: TypedFlow<M, Origin, Call>, _ link: String, model: M, carried: any FlowValue, ctx: FlowGateWake = .first
    ) -> LinkRun<M> where M.Frame == FlowNoFrame {
        run(flow, link, model: model, frame: FlowNoFrame(), carried: carried, ctx: ctx)
    }

    /// The typed run for a host with a frame (plan §7.5).
    package static func run<M: FlowHost, Origin, Call>(
        _ flow: TypedFlow<M, Origin, Call>, _ link: String, model: M, frame: M.Frame, carried: any FlowValue, ctx: FlowGateWake = .first
    ) -> LinkRun<M> {
        let definition = flow.definition
        guard let index = definition.links.firstIndex(where: { $0.name == link }) else {
            fatalError("FlowHarness: \(link) isn't a link of flow \(definition.name); its links are \(definition.links.map(\.name))")
        }
        return run(definition, at: index, model: model, frame: frame, carried: carried, ctx: ctx)
    }

    /// What is wrong with a flow host's model after a run that ended every flow (a test's last
    /// check, plan §6), one line each; empty when nothing is.
    /// - Each instance ended once: `endedTwice` is 0, and no instance is on record.
    /// - Nothing of an instance is left: no request in flight, none retiring (so every late
    ///   result has come), no input turn pending, no scope still claimed.
    /// - Everything acquired was released: `unreleased`, the host's own count of what its links
    ///   acquired (`acquires:`) and the engine hasn't released yet (`flowReleaseAcquired`; the
    ///   count is the host's). It has no default: a call that left it out would read as
    ///   "everything was released" and have checked nothing. A host that acquires nothing writes
    ///   `unreleased: 0`.
    /// - No wait went wrong: none lost, none a stray, and none ended by the core's own end
    ///   in place of the engine's walk (the D28 backstop).
    /// - The commit read no clock (D27).
    /// - `domain`: the test's own invariant (one session per player, for a join); it returns
    ///   what is wrong, or nil.
    ///
    /// A test that ends its run with late results still out checks after the last one; one that
    /// expects a count to be nonzero (a case about a lost wait) reads that count itself and
    /// names it in `allowing`.
    package static func violations<M: FlowHost>(
        after model: M, unreleased: Int, allowing: Set<Allowed> = [], domain: (M) -> String? = { _ in nil }
    ) -> [String] {
        let flows = model.flows
        var found: [String] = []
        func check(_ allowed: Allowed?, _ holds: Bool, _ text: @autoclosure () -> String) {
            if holds { return }
            if let allowed, allowing.contains(allowed) { return }
            found.append(text())
        }
        check(nil, flows.endedTwice == 0, "\(flows.endedTwice) instance(s) ended twice")
        check(nil, flows.records.isEmpty, "\(flows.records.count) instance(s) still on record: \(flows.records.keys.sorted())")
        check(nil, flows.inFlight.isEmpty, "\(flows.inFlight.count) request(s) still in flight")
        check(.retiring, flows.retiring.isEmpty, "\(flows.retiring.count) request(s) still retiring: a late result hasn't come")
        check(nil, flows.inputTurns.isEmpty, "\(flows.inputTurns.count) input turn(s) still pending")
        check(nil, flows.latest.isEmpty, "\(flows.latest.count) scope(s) still claimed: \(flows.latest.keys.map(\.name).sorted())")
        check(nil, unreleased == 0, "\(unreleased) acquire(s) not released")
        check(.lostWaits, flows.lostWaits == 0, "\(flows.lostWaits) wait(s) lost outside the engine")
        check(.strayFlowWaits, flows.strayFlowWaits == 0, "\(flows.strayFlowWaits) flow wait(s) ended that were no instance's own")
        check(.waitEndedForAFlow, flows.waitEndedForAFlow == 0, "\(flows.waitEndedForAFlow) flow wait(s) ended by the core's end or a reply, not by the engine")
        check(nil, flows.commitClockReads == 0, "\(flows.commitClockReads) commit(s) read the clock")
        if let wrong = domain(model) { found.append("the domain's invariant: \(wrong)") }
        return found
    }

    /// What a flow host's model has handed off and not yet got back (D43): work that will step
    /// the flow again without anyone outside sending a step, and the host work it has pending. A
    /// test's settle reads these, and each is counted in the step that makes the hand-off, never
    /// at its arrival: the commit that arms a timer writes the record's `timerAt`, the step that
    /// parks a gate's timed wait writes its `waitDeadline`, the commit that files a request
    /// writes `inFlight`, the commit that queues a resume sets the record's `resumeQueued`, and
    /// the step that takes a result for the land's tick appends it to `inputTurns`. So a model
    /// read between the hand-off's step and its arrival already counts it, and a settle that
    /// waits for all five to be zero can't return in that gap.
    ///
    /// An input turn differs from the other four: it is pending host work, which steps only when
    /// the host takes it (its tick), not by itself. An untimed parked wait isn't a hand-off:
    /// nothing comes for it until somebody releases it. A request whose instance ended
    /// (`retiring`) isn't one either: its late result changes no instance (`violations` reads it).
    package struct HandOffs: Equatable, Sendable, CustomStringConvertible {
        /// Timers armed: records with `timerAt` (`FlowTable.records`).
        package let timers: Int
        /// Timed waits parked: records with `waitDeadline` (`FlowTable.records`). Their barrier
        /// deadline steps the flow when it is reached, as a timer does.
        package let waitDeadlines: Int
        /// Requests filed and not yet resulted or abandoned (`FlowTable.inFlight`).
        package let requests: Int
        /// Resumes queued and not yet stepped: records with `resumeQueued` (`FlowTable.records`).
        package let resumes: Int
        /// Results appended to the land's input turns and not yet taken (`FlowTable.inputTurns`):
        /// pending host work.
        package let inputTurns: Int

        package init(timers: Int, waitDeadlines: Int, requests: Int, resumes: Int, inputTurns: Int) {
            self.timers = timers
            self.waitDeadlines = waitDeadlines
            self.requests = requests
            self.resumes = resumes
            self.inputTurns = inputTurns
        }

        /// Nothing is out: no step will come for a flow unless something outside sends one.
        package var isQuiet: Bool { timers == 0 && waitDeadlines == 0 && requests == 0 && resumes == 0 && inputTurns == 0 }

        /// Each count with the table it was read from, for a settle's refusal.
        package var description: String {
            "\(timers) timer(s) armed (FlowTable.records, timerAt), \(waitDeadlines) timed wait(s) parked (FlowTable.records, waitDeadline), "
                + "\(requests) request(s) in flight (FlowTable.inFlight), "
                + "\(resumes) resume(s) queued (FlowTable.records, resumeQueued), \(inputTurns) input turn(s) pending (FlowTable.inputTurns)"
        }
    }

    /// The hand-offs `model` has out, read from its flow table.
    package static func handOffs<M: FlowHost>(of model: M) -> HandOffs {
        let flows = model.flows
        return HandOffs(
            timers: flows.records.values.count { $0.timerAt != nil },
            waitDeadlines: flows.records.values.count { $0.waitDeadline != nil },
            requests: flows.inFlight.count,
            resumes: flows.records.values.count { $0.resumeQueued },
            inputTurns: flows.inputTurns.count)
    }

    /// A count `violations(after:)` lets be nonzero, for the case that is about it.
    package enum Allowed: Hashable, Sendable {
        /// Requests whose worker hasn't returned yet (checked before the last late result).
        case retiring
        case lostWaits
        case strayFlowWaits
        case waitEndedForAFlow
    }
}
