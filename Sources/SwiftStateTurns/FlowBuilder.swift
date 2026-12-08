// #954 step 3: a flow's typed spelling (plan §3.1–§3.3). A method chain names each link by a case
// of the flow's phase enum and types each seam; `end()` lowers it to the engine's `FlowDefinition`.

/// A flow's phases: one case per link, in the links' order. The case names are the stable names
/// a record and a log use (D2, D4), and the declared order is what an exit compares against
/// (`phase < .grant`).
package protocol FlowPhase: Hashable, Sendable, CaseIterable, Comparable {}

extension FlowPhase {
    /// The case's position in its declaration.
    package var flowIndex: Int {
        var index = 0
        for phase in Self.allCases {
            if phase == self { return index }
            index += 1
        }
        preconditionFailure("\(Self.self).allCases doesn't hold \(self)")
    }

    /// The case's name.
    package var flowName: String { String(describing: self) }

    package static func < (a: Self, b: Self) -> Bool { a.flowIndex < b.flowIndex }
}

/// What a gate hands on: its value, and whether it waited before it opened.
package struct Gated<Value: FlowValue>: FlowValue {
    package var value: Value
    package var waited: Bool
    package init(value: Value, waited: Bool) {
        self.value = value
        self.waited = waited
    }
    package static func _plainDataCheck() { PlainDataCheck.field(Value?.none) }
}

/// The cancel contract's commit point (D6): past the link that carries it the caller's cancel
/// isn't read, and no gate parks the caller.
package enum FlowCommit: Sendable { case cancelContract }

/// Whether a gate may park the caller on the barrier: only before the commit link. Past it the
/// wait's key is `Never`, so `.wait` can't be built.
package protocol FlowWaitPolicy { associatedtype Key }
package enum FlowCallerWaits<M: FlowHost>: FlowWaitPolicy { package typealias Key = M.BarrierKey }
package enum FlowNoWaits: FlowWaitPolicy { package typealias Key = Never }

/// What a typed gate's body returns.
package enum FlowGate<Next: FlowValue, Waits: FlowWaitPolicy> {
    case open(Next)
    case wait(Waits.Key, timeout: Duration? = nil)
}

/// One marker pair per exit, so a missing exit's error names it.
package enum NoDrainExit {}
package enum DrainExit {}
package enum NoSupersededExit {}
package enum SupersededExit {}
package enum NoCancelledExit {}
package enum CancelledExit {}
package enum NoFailureExit {}
package enum FailureExit {}

/// The links and exits a chain has collected so far, erased as the engine holds them.
struct FlowParts<M: FlowHost, Phase: FlowPhase>: Sendable {
    var name: String
    var phases: [Phase] = []
    var links: [FlowLink<M>] = []
    var commitLink: Int?
    var holds: [String] = []
    var onDrain: (@Sendable (M, Int) -> FlowExit<any FlowValue>)?
    var onSuperseded: (@Sendable (M, Int) -> FlowExit<any FlowValue>)?
    var onCancelled: (@Sendable (M, Int) -> FlowExit<any FlowValue>)?
    var onFailure: (@Sendable (M, Int, any Error) -> FlowExit<any FlowValue>)?

    func adding(_ phase: Phase, _ link: FlowLink<M>, commits: Bool) -> Self {
        var next = self
        if commits { next.commitLink = links.count }
        next.phases.append(phase)
        next.links.append(link)
        return next
    }

    /// The trap's message for a carried value of another type than the seam's: the chain's types
    /// rule it out, so it means the engine delivered a value to the wrong link.
    func mismatch<T>(_ phase: Phase, _: T.Type) -> @Sendable (any FlowValue) -> String {
        let name = name
        return { value in "flow \(name): link \(phase.flowName) got \(type(of: value)), its seam is \(T.self)" }
    }
}

/// What is wrong with a flow whose links name `links`, or nil: every case of the phase enum
/// names exactly one link, in the declared order.
package func flowPhaseError<Phase: FlowPhase>(_ links: [Phase], flow: String) -> String? {
    let declared = Array(Phase.allCases)
    if links == declared { return nil }
    return "flow \(flow): its links are \(links.map(\.flowName)), its phases \(declared.map(\.flowName)): each phase names one link, in order"
}

func flowErase<Reply: FlowValue>(_ exit: FlowExit<Reply>) -> FlowExit<any FlowValue> {
    switch exit {
    case .done(let value): .done(value)
    case .refused(let error): .refused(error)
    case .failed(let error): .failed(error)
    }
}

func flowCast<T>(_ value: any FlowValue, _ mismatch: (any FlowValue) -> String) -> T {
    guard let typed = value as? T else { preconditionFailure(mismatch(value)) }
    return typed
}

/// A flow being written: its links so far. `Carried` is what the next link gets; `Waits` says
/// whether a gate may still park the caller (before the commit link).
///
/// ```swift
/// Flow(JoinLink.self, on: Machine.self, call: Call.self)
///     .validate(.intake, yields: Admitted.self) { m, call in … } apply: { m, call, plan in … }
///     .gate(.takeover, yields: Admitted.self, maxRuns: 2) { m, admitted, waited in … }
///     .prepare(.join, resolving: Outputs.self, yields: Reply.self, commits: .cancelContract) { m, gated in … }
///         validate: { m, outputs in … } apply: { m, outputs, plan in … }
///     .onDrain { m, phase in … } .onSuperseded { … } .onCancelled { … } .onFailure { … }
///     .end()
/// ```
package struct Flow<M: FlowHost, Phase: FlowPhase, Carried: FlowValue, Waits: FlowWaitPolicy>: Sendable {
    var parts: FlowParts<M, Phase>
}

extension Flow where Waits == FlowCallerWaits<M> {
    /// A flow started by a caller's `call`. `name` defaults to the phase enum's name.
    package init(_ phase: Phase.Type, on machine: M.Type, call: Carried.Type, name: String? = nil) {
        parts = FlowParts(name: name ?? String(describing: Phase.self))
    }

    /// The commit link, as an `.apply`.
    package func apply<Next: FlowValue>(
        _ phase: Phase, yields: Next.Type, commits: FlowCommit,
        _ apply: @escaping @Sendable (inout M, Carried) -> Next
    ) -> Flow<M, Phase, Next, FlowNoWaits> {
        .init(parts: parts.adding(phase, applyLink(phase, apply), commits: true))
    }

    /// The commit link, as a `.validate`.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, yields: Next.Type, commits: FlowCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, takesHold: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> Flow<M, Phase, Next, FlowNoWaits> {
        .init(parts: parts.adding(phase, validateLink(phase, supersedes, takesHold, validate, apply), commits: true))
    }

    /// The commit link, as a `.prepare`.
    package func prepare<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, resolving: Resolved.Type, yields: Next.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> M.FlowRequest,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Flow<M, Phase, Next, FlowNoWaits> {
        .init(parts: parts.adding(phase, prepareLink(phase, deadline, runsIn, prepare, validate, apply), commits: true))
    }
}

extension Flow {
    package typealias Then<Next: FlowValue> = Flow<M, Phase, Next, Waits>

    /// A link that only writes: its `apply` runs in the step that delivered its input.
    package func apply<Next: FlowValue>(
        _ phase: Phase, yields: Next.Type,
        _ apply: @escaping @Sendable (inout M, Carried) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(phase, applyLink(phase, apply), commits: false))
    }

    /// A link that decides with no request: `validate` and `apply` run back to back, one segment.
    /// `supersedes`: the scope its first run claims, read from its input. `takesHold`: a hold its
    /// `apply` takes, provisional until the step commits.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, yields: Next.Type,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, takesHold: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(phase, validateLink(phase, supersedes, takesHold, validate, apply), commits: false))
    }

    /// A link with a request: `prepare` returns it, and its result (`Resolved`) reaches
    /// `validate` and `apply` in one segment, in the completion's step or, with
    /// `runsIn: .inputTurn`, in the land's input turn the result is appended as.
    package func prepare<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, resolving: Resolved.Type, yields: Next.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> M.FlowRequest,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(phase, prepareLink(phase, deadline, runsIn, prepare, validate, apply), commits: false))
    }

    /// A gate: its body reads and returns `.open` or `.wait`; it runs again after each wait, up
    /// to `maxRuns` times. The next link gets the opened value and whether the gate waited.
    package func gate<Next: FlowValue>(
        _ phase: Phase, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (M, Carried, _ waited: Bool) -> FlowGate<Next, Waits>
    ) -> Then<Gated<Next>> {
        let mismatch = parts.mismatch(phase, Carried.self)
        let link = FlowLink<M>.gate(phase.flowName, maxRuns: maxRuns) { host, erased, waited in
            switch body(host, flowCast(erased, mismatch), waited) {
            case .open(let next):
                return .open(Gated(value: next, waited: waited))
            case .wait(let key, let timeout):
                // `Waits.Key` is the host's barrier key wherever a `.wait` can be built.
                guard let key = key as? M.BarrierKey else { preconditionFailure("a gate's wait key is the host's barrier key") }
                return .wait(key, timeout: timeout)
            }
        }
        return .init(parts: parts.adding(phase, link, commits: false))
    }

    func applyLink<Next: FlowValue>(_ phase: Phase, _ apply: @escaping @Sendable (inout M, Carried) -> Next) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        return .apply(phase.flowName) { host, erased in apply(&host, flowCast(erased, mismatch)) }
    }

    func validateLink<Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, _ supersedes: (@Sendable (Carried) -> FlowScope)?, _ takesHold: String?,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        var scope: (@Sendable (any FlowValue) -> FlowScope)?
        if let supersedes { scope = { erased in supersedes(flowCast(erased, mismatch)) } }
        return .validate(phase.flowName, supersedes: scope, takesHold: takesHold,
                         decision: FlowDecision(input: Carried.self, mismatch: mismatch, validate: validate, apply: apply))
    }

    func prepareLink<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, Carried) -> M.FlowRequest,
        _ validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        return .prepare(phase.flowName, deadline: deadline, runsIn: runsIn,
                        prepare: { host, erased in prepare(host, flowCast(erased, mismatch)) },
                        decision: FlowDecision(input: Resolved.self, mismatch: parts.mismatch(phase, Resolved.self), validate: validate, apply: apply))
    }

    /// The exits follow the last link: `Carried` is now the flow's reply.
    var ending: FlowEnding<M, Phase, Carried, NoDrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit> { .init(parts: parts) }

    package func onDrain(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Carried, DrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit> { ending.onDrain(exit) }
    package func onSuperseded(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Carried, NoDrainExit, SupersededExit, NoCancelledExit, NoFailureExit> { ending.onSuperseded(exit) }
    package func onCancelled(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Carried, NoDrainExit, NoSupersededExit, CancelledExit, NoFailureExit> { ending.onCancelled(exit) }
    package func onFailure(_ exit: @escaping @Sendable (M, Phase, any Error) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Carried, NoDrainExit, NoSupersededExit, NoCancelledExit, FailureExit> { ending.onFailure(exit) }
}

/// A flow whose links are written: its exits, each required exactly once (plan §3.3), and its
/// holds. `end()` exists only when all four exits are given.
package struct FlowEnding<M: FlowHost, Phase: FlowPhase, Reply: FlowValue, Drain, Superseded, Cancelled, Failure>: Sendable {
    var parts: FlowParts<M, Phase>

    /// Holds the engine releases on every exit.
    package func holds(_ holds: String...) -> Self {
        var next = self
        next.parts.holds += holds
        return next
    }
}

extension FlowEnding where Drain == NoDrainExit {
    /// The land is draining: what the caller gets, by the phase the instance stopped at.
    package func onDrain(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Reply, DrainExit, Superseded, Cancelled, Failure> {
        var parts = parts
        let phases = parts.phases
        parts.onDrain = { host, link in flowErase(exit(host, phases[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Superseded == NoSupersededExit {
    /// A newer instance claimed the scope.
    package func onSuperseded(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Reply, Drain, SupersededExit, Cancelled, Failure> {
        var parts = parts
        let phases = parts.phases
        parts.onSuperseded = { host, link in flowErase(exit(host, phases[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Cancelled == NoCancelledExit {
    /// The caller cancelled, before the commit link.
    package func onCancelled(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Reply, Drain, Superseded, CancelledExit, Failure> {
        var parts = parts
        let phases = parts.phases
        parts.onCancelled = { host, link in flowErase(exit(host, phases[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Failure == NoFailureExit {
    /// A request failed, a `validate` refused, or a deadline or a gate's bound ran out.
    package func onFailure(_ exit: @escaping @Sendable (M, Phase, any Error) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Reply, Drain, Superseded, Cancelled, FailureExit> {
        var parts = parts
        let phases = parts.phases
        parts.onFailure = { host, link, error in flowErase(exit(host, phases[link], error)) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit, Failure == FailureExit {
    /// The finished flow, as the engine runs it. Traps unless every case of the phase enum names
    /// exactly one link, in the declared order: a flow is checked once, when it is built.
    package func end() -> FlowDefinition<M> {
        if let error = flowPhaseError(parts.phases, flow: parts.name) { preconditionFailure(error) }
        guard let onDrain = parts.onDrain, let onSuperseded = parts.onSuperseded,
              let onCancelled = parts.onCancelled, let onFailure = parts.onFailure else {
            preconditionFailure("flow \(parts.name): an exit is missing")
        }
        return FlowDefinition(name: parts.name, links: parts.links, commitLink: parts.commitLink, holds: parts.holds,
                              onDrain: onDrain, onSuperseded: onSuperseded, onCancelled: onCancelled, onFailure: onFailure)
    }
}
