// #954 step 3: a flow's typed spelling (plan §3.1–§3.3). A method chain names each link by a case
// of the flow's phase enum and types each seam; `end()` lowers it to the engine's `FlowDefinition`,
// and the host begins it through its typed start (`FlowSet.add`).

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

/// Why a typed gate's body runs: its first run, or the event that woke it. `Resolved` is the
/// type the gate's requests resolve to (`resolving:`), `Never` for a gate that files none.
package enum FlowWake<Resolved: Sendable>: Sendable {
    case first
    case released
    case result(Resolved)
    case timer

    package var isFirst: Bool { if case .first = self { true } else { false } }
}

/// What a typed gate's body returns: `.open`, `.wait`, `.after`, and `.request` in a gate that
/// declares what its requests resolve to.
package struct FlowGate<M: FlowHost, Resolved: Sendable, Next: FlowValue, Waits: FlowWaitPolicy> {
    enum Step {
        case open(Next)
        case wait(Waits.Key, Duration?)
        case request(M.FlowRequest, Duration?)
        case after(Duration)
    }
    let step: Step

    package static func open(_ value: Next) -> Self { .init(step: .open(value)) }
    /// Parks the caller on `key` until its release, or `timeout`.
    package static func wait(_ key: Waits.Key, timeout: Duration? = nil) -> Self { .init(step: .wait(key, timeout)) }
    /// Runs the gate again after `delay`: a re-check is deferred, never a loop in one step.
    package static func after(_ delay: Duration) -> Self { .init(step: .after(delay)) }
}

extension FlowGate where Resolved: FlowValue {
    /// Files a request; the gate runs again with its result as the wake (`.result`).
    package static func request(_ ask: FlowAsk<M, Resolved>, deadline: Duration? = nil) -> Self { .init(step: .request(ask.request, deadline)) }
}

/// A host's request with the type its result resolves to. A typed link files only an ask of
/// the type it resolves, so the host states the pairing once, where it declares the request
/// (`extension FlowAsk where M == Host, Resolved == Outputs { static func resolve(…) -> Self }`),
/// not at each link. The tie is as strong as those constructors: the worker's result still
/// reaches the engine erased, so the engine's check of it against the link's type, before the
/// link reads it (`FlowError.mismatch`), is the guard, and the ask only keeps a link from
/// filing a request declared for another type.
package struct FlowAsk<M: FlowHost, Resolved: FlowValue>: Sendable {
    let request: M.FlowRequest
    package init(_ request: M.FlowRequest, resolving: Resolved.Type) { self.request = request }
}

/// A flow's origin: a caller's call (it is answered, and can cancel and wait), or a trigger with
/// no caller (the adapter's chains).
package enum FlowCaller {}
package enum FlowTrigger {}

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
    /// What the flow begins with: the engine checks the host's value against it.
    var call: FlowTypeCheck?
    /// Whether the flow has a caller: the engine checks the begin against it.
    var hasCaller: Bool?
    /// Whether a begin on a draining land is refused (#1208); nil: the engine's default.
    var refusesDuringDrain: Bool?
    var phases: [Phase] = []
    var links: [FlowLink<M>] = []
    var commitLink: Int?
    /// How many links claim a scope (`supersedes:`): at most one may (D46), and none on a flow
    /// that declares `.unsuperseded()`.
    var claims = 0
    /// Whether the flow declared `.unsuperseded()`.
    var unsuperseded = false
    var acquires: [String] = []
    /// What the links acquire (`acquires:`), which `end()` checks against `acquires`.
    var acquiredByLinks: [String] = []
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

    func claiming(_ claims: Bool, acquiring name: String?) -> Self {
        var next = self
        if claims { next.claims += 1 }
        if let name { next.acquiredByLinks.append(name) }
        return next
    }

    /// The trap's message for a carried value of another type than the seam's (`flowCast`).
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

/// What is wrong with `.unsuperseded()` on a flow, or nil: a flow with a link that claims a scope
/// (`supersedes:`) can be superseded, so it needs `onSuperseded`.
package func flowScopeError(unsuperseded: Bool, claimsScope: Bool, flow: String) -> String? {
    guard unsuperseded, claimsScope else { return nil }
    return "flow \(flow): .unsuperseded() on a flow with a link that claims a scope (supersedes:)"
}

/// What is wrong with a flow's claims, or nil: at most one link claims a scope (`supersedes:`).
/// An instance has one scope, and the engine keeps the first claim, so a second link's claim
/// would be dropped without a word (#954's D46).
package func flowClaimsError(claims: Int, flow: String) -> String? {
    guard claims > 1 else { return nil }
    return "flow \(flow): \(claims) links claim a scope (supersedes:); an instance has one scope, so one link claims it"
}

/// What is wrong with what a flow acquires, or nil: every name a link acquires (`acquires:`) is
/// declared with `.acquires(…)`, and every declared name is acquired by a link. The two lists are
/// compared as sets of names: two links may acquire the same name, and the engine releases once
/// per acquire. ("Hold" is the turn core's word for a key held while inputs queue behind it.)
package func flowAcquiresError(declared: [String], taken: [String], flow: String) -> String? {
    let undeclared = taken.filter { !declared.contains($0) }
    let untaken = declared.filter { !taken.contains($0) }
    if undeclared.isEmpty, untaken.isEmpty { return nil }
    return "flow \(flow): its links acquire \(taken), it declares \(declared): each name a link acquires is declared, and each declared name is acquired"
}

/// A link's cast of the value it is handed back to its seam's type. Two kinds of value reach it:
/// - one the previous link of the same chain returned, or the gate's own carried value: the
///   builder's types rule a mismatch out;
/// - one the host filled (the value the flow began with, a request's result): the engine has
///   already checked it against the definition's `call` or the link's resolved type, and ended
///   the instance with `FlowError.mismatch` on a wrong one, before the link's closure ran.
/// So the trap is the engine's own invariant: it means the engine handed a link a value it
/// didn't check, never that a host or a worker sent a wrong value.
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
///     .gate(.takeover, yields: Admitted.self, maxRuns: 2) { m, admitted, wake in … }
///     .prepare(.join, resolving: Outputs.self, yields: Reply.self, commits: .cancelContract) { m, gated in … }
///         validate: { m, outputs in … } apply: { m, outputs, plan in … }
///     .onDrain { m, phase in … } .onSuperseded { … } .onCancelled { … } .onFailure { … }
///     .end()
/// ```
package struct Flow<M: FlowHost, Phase: FlowPhase, Origin, Call: FlowValue, Carried: FlowValue, Waits: FlowWaitPolicy>: Sendable {
    var parts: FlowParts<M, Phase>

    /// How many of the links so far claim a scope (`supersedes:`): what `end()` checks (D46).
    package var claimingLinks: Int { parts.claims }
}

extension Flow where Origin == FlowCaller, Waits == FlowCallerWaits<M>, Call == Carried {
    /// A flow started by a caller's `call`. `name` defaults to the phase enum's name.
    package init(_ phase: Phase.Type, on machine: M.Type, call: Call.Type, name: String? = nil) {
        parts = FlowParts(name: name ?? String(describing: Phase.self), call: FlowTypeCheck(Call.self), hasCaller: true)
    }
}

extension Flow where Origin == FlowCaller, Waits == FlowCallerWaits<M> {

    /// The commit link, as an `.apply`.
    package func apply<Next: FlowValue>(
        _ phase: Phase, yields: Next.Type, commits: FlowCommit,
        _ apply: @escaping @Sendable (inout M, Carried) -> Next
    ) -> Flow<M, Phase, Origin, Call, Next, FlowNoWaits> {
        .init(parts: parts.adding(phase, applyLink(phase, apply), commits: true))
    }

    /// The commit link, as a `.validate`.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, yields: Next.Type, commits: FlowCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> Flow<M, Phase, Origin, Call, Next, FlowNoWaits> {
        .init(parts: parts.adding(phase, validateLink(phase, supersedes, acquires, validate, apply), commits: true).claiming(supersedes != nil, acquiring: acquires))
    }

    /// The commit link, as a `.prepare`.
    package func prepare<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, resolving: Resolved.Type, yields: Next.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<M, Resolved>,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Flow<M, Phase, Origin, Call, Next, FlowNoWaits> {
        .init(parts: parts.adding(phase, prepareLink(phase, deadline, runsIn, prepare, validate, apply), commits: true))
    }
}

extension Flow where Origin == FlowTrigger, Waits == FlowNoWaits, Call == Carried {
    /// A flow started by a trigger, with no caller: nobody is answered, no gate parks a caller
    /// and there is no commit link. It declares `.uncancellable()` in place of `onCancelled`.
    package init(_ phase: Phase.Type, on machine: M.Type, trigger: Call.Type, name: String? = nil) {
        parts = FlowParts(name: name ?? String(describing: Phase.self), call: FlowTypeCheck(Call.self), hasCaller: false)
    }
}

extension Flow {
    package typealias Then<Next: FlowValue> = Flow<M, Phase, Origin, Call, Next, Waits>

    /// A link that only writes: its `apply` runs in the step that delivered its input.
    package func apply<Next: FlowValue>(
        _ phase: Phase, yields: Next.Type,
        _ apply: @escaping @Sendable (inout M, Carried) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(phase, applyLink(phase, apply), commits: false))
    }

    /// A link that decides with no request: `validate` and `apply` run back to back, one segment.
    /// `supersedes`: the scope it claims when it accepts (once), read from its input; a refusal
    /// claims nothing (#1182). `acquires`: a name its
    /// `apply` takes, provisional until the step commits.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, yields: Next.Type,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(phase, validateLink(phase, supersedes, acquires, validate, apply), commits: false).claiming(supersedes != nil, acquiring: acquires))
    }

    /// A link with a request: `prepare` returns it, and its result (`Resolved`) reaches
    /// `validate` and `apply` in one segment, in the completion's step or, with
    /// `runsIn: .inputTurn`, in the land's input turn the result is appended as.
    package func prepare<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, resolving: Resolved.Type, yields: Next.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<M, Resolved>,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(phase, prepareLink(phase, deadline, runsIn, prepare, validate, apply), commits: false))
    }

    /// A gate: its body reads and returns `.open`, `.wait` or `.after`; it runs again after each
    /// wait or timer, up to `maxRuns` times, and is told why (`wake`). The next link gets the
    /// opened value and whether the gate waited.
    package func gate<Next: FlowValue>(
        _ phase: Phase, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (M, Carried, FlowWake<Never>) -> FlowGate<M, Never, Next, Waits>
    ) -> Then<Gated<Next>> {
        // `FlowTypeCheck(Never.self)` accepts no value, so the engine ends an instance whose
        // gate gets a result before this closure could run.
        .init(parts: parts.adding(phase, gateLink(phase, maxRuns, FlowTypeCheck(Never.self), body) { _ in
            preconditionFailure("a gate that declares no `resolving:` files no request")
        }, commits: false))
    }

    /// A gate that files requests: `resolving:` names what they resolve to, and a result reaches
    /// the body as its wake, `.result`. The carried value stays the previous link's.
    package func gate<Resolved: FlowValue, Next: FlowValue>(
        _ phase: Phase, resolving: Resolved.Type, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (M, Carried, FlowWake<Resolved>) -> FlowGate<M, Resolved, Next, Waits>
    ) -> Then<Gated<Next>> {
        let mismatch = parts.mismatch(phase, Resolved.self)
        return .init(parts: parts.adding(phase, gateLink(phase, maxRuns, FlowTypeCheck(Resolved.self), body) { flowCast($0, mismatch) }, commits: false))
    }

    func gateLink<Resolved: Sendable, Next: FlowValue>(
        _ phase: Phase, _ maxRuns: Int, _ resolves: FlowTypeCheck,
        _ body: @escaping @Sendable (M, Carried, FlowWake<Resolved>) -> FlowGate<M, Resolved, Next, Waits>,
        _ resolved: @escaping @Sendable (any FlowValue) -> Resolved
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        return .gate(phase.flowName, maxRuns: maxRuns, resolves: resolves) { host, erased, wake in
            let typed: FlowWake<Resolved> = switch wake {
            case .first: .first
            case .released: .released
            case .result(let value): .result(resolved(value))
            case .timer: .timer
            }
            switch body(host, flowCast(erased, mismatch), typed).step {
            case .open(let next):
                return .open(Gated(value: next, waited: !wake.isFirst))
            case .wait(let key, let timeout):
                // `Waits.Key` is the host's barrier key wherever a `.wait` can be built.
                guard let key = key as? M.BarrierKey else { preconditionFailure("a gate's wait key is the host's barrier key") }
                return .wait(key, timeout: timeout)
            case .request(let request, let deadline):
                return .request(request, deadline: deadline)
            case .after(let delay):
                return .after(delay)
            }
        }
    }

    /// A delay: the next link gets the same value in the timer's step, after the seam checks.
    package func after(_ phase: Phase, delay: Duration) -> Self {
        .init(parts: parts.adding(phase, .after(phase.flowName, delay: delay), commits: false))
    }

    func applyLink<Next: FlowValue>(_ phase: Phase, _ apply: @escaping @Sendable (inout M, Carried) -> Next) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        return .apply(phase.flowName) { host, erased in apply(&host, flowCast(erased, mismatch)) }
    }

    func validateLink<Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, _ supersedes: (@Sendable (Carried) -> FlowScope)?, _ acquires: String?,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        var scope: (@Sendable (any FlowValue) -> FlowScope)?
        if let supersedes { scope = { erased in supersedes(flowCast(erased, mismatch)) } }
        return .validate(phase.flowName, supersedes: scope, acquires: acquires,
                         decision: FlowDecision(input: Carried.self, mismatch: mismatch, validate: validate, apply: apply))
    }

    func prepareLink<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ phase: Phase, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<M, Resolved>,
        _ validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(phase, Carried.self)
        return .prepare(phase.flowName, deadline: deadline, runsIn: runsIn,
                        prepare: { host, erased in prepare(host, flowCast(erased, mismatch)).request },
                        decision: FlowDecision(input: Resolved.self, mismatch: parts.mismatch(phase, Resolved.self), validate: validate, apply: apply))
    }

    /// The exits follow the last link: `Carried` is now the flow's reply.
    var ending: FlowEnding<M, Phase, Origin, Call, Carried, NoDrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit> { .init(parts: parts) }

    package func onDrain(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Origin, Call, Carried, DrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit> { ending.onDrain(exit) }
    package func onSuperseded(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Origin, Call, Carried, NoDrainExit, SupersededExit, NoCancelledExit, NoFailureExit> { ending.onSuperseded(exit) }
    package func unsuperseded()
        -> FlowEnding<M, Phase, Origin, Call, Carried, NoDrainExit, SupersededExit, NoCancelledExit, NoFailureExit> { ending.unsuperseded() }
    package func onFailure(_ exit: @escaping @Sendable (M, Phase, any Error) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Origin, Call, Carried, NoDrainExit, NoSupersededExit, NoCancelledExit, FailureExit> { ending.onFailure(exit) }
}

/// A flow whose links are written: its exits, each required exactly once (plan §3.3), and its
/// acquires. `end()` exists only when all four exits are given.
package struct FlowEnding<M: FlowHost, Phase: FlowPhase, Origin, Call: FlowValue, Reply: FlowValue, Drain, Superseded, Cancelled, Failure>: Sendable {
    var parts: FlowParts<M, Phase>

    /// Declares what the flow's links acquire (`acquires:`). The engine releases what an
    /// instance's record acquired, on every exit; this list is the flow's statement of it, which
    /// `end()` checks both ways: a link's acquire that isn't declared here is refused, and so is
    /// a declared name no link acquires. A write an `.apply` makes on its own isn't an acquire.
    package func acquires(_ acquires: String...) -> Self {
        var next = self
        next.parts.acquires += acquires
        return next
    }

    /// Declares that the flow's begin runs during a drain: a begin on a draining land runs link 0
    /// instead of exiting with `onDrain` (#1208). Only the begin: a later seam of the flow still
    /// checks the drain (§4.2 check 2) and exits with `onDrain` there. For the framework's flows
    /// that the drain needs (the leave, the drain, the stop). Without it, a flow begun with no
    /// caller (a trigger, or a handler begun with no caller) is refused on a draining land, and
    /// a caller's flow is left to the host's intake check.
    package func runsDuringDrain() -> Self {
        var next = self
        next.parts.refusesDuringDrain = false
        return next
    }
}

extension FlowEnding where Drain == NoDrainExit {
    /// The land is draining: what the caller gets, by the phase the instance stopped at.
    package func onDrain(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Origin, Call, Reply, DrainExit, Superseded, Cancelled, Failure> {
        var parts = parts
        let phases = parts.phases
        parts.onDrain = { host, link in flowErase(exit(host, phases[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Superseded == NoSupersededExit {
    /// A newer instance claimed the scope.
    package func onSuperseded(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Origin, Call, Reply, Drain, SupersededExit, Cancelled, Failure> {
        var parts = parts
        let phases = parts.phases
        parts.onSuperseded = { host, link in flowErase(exit(host, phases[link])) }
        return .init(parts: parts)
    }
}

extension Flow where Origin == FlowCaller {
    package func onCancelled(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Carried>)
        -> FlowEnding<M, Phase, Origin, Call, Carried, NoDrainExit, NoSupersededExit, CancelledExit, NoFailureExit> { ending.onCancelled(exit) }
}

extension Flow where Origin == FlowTrigger {
    package func uncancellable()
        -> FlowEnding<M, Phase, Origin, Call, Carried, NoDrainExit, NoSupersededExit, CancelledExit, NoFailureExit> { ending.uncancellable() }
}

extension FlowEnding where Superseded == NoSupersededExit {
    /// The flow has no scope, so nothing supersedes it: in place of `onSuperseded`. `end()`
    /// refuses it on a flow with a link that claims one.
    package func unsuperseded() -> FlowEnding<M, Phase, Origin, Call, Reply, Drain, SupersededExit, Cancelled, Failure> {
        var parts = parts
        parts.unsuperseded = true
        // Never run: with no scope the seam's fence check has nothing to read.
        parts.onSuperseded = { _, _ in .failed(FlowError.landClosed) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Cancelled == NoCancelledExit, Origin == FlowTrigger {
    /// The flow has no caller, so nothing cancels it: in place of `onCancelled`.
    package func uncancellable() -> FlowEnding<M, Phase, Origin, Call, Reply, Drain, Superseded, CancelledExit, Failure> {
        var parts = parts
        // Never run: a cancel is a caller's.
        parts.onCancelled = { _, _ in .failed(CancellationError()) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Cancelled == NoCancelledExit, Origin == FlowCaller {
    /// The caller cancelled, before the commit link.
    package func onCancelled(_ exit: @escaping @Sendable (M, Phase) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Origin, Call, Reply, Drain, Superseded, CancelledExit, Failure> {
        var parts = parts
        let phases = parts.phases
        parts.onCancelled = { host, link in flowErase(exit(host, phases[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Failure == NoFailureExit {
    /// A request failed, a `validate` refused, or a deadline or a gate's bound ran out.
    package func onFailure(_ exit: @escaping @Sendable (M, Phase, any Error) -> FlowExit<Reply>)
        -> FlowEnding<M, Phase, Origin, Call, Reply, Drain, Superseded, Cancelled, FailureExit> {
        var parts = parts
        let phases = parts.phases
        parts.onFailure = { host, link, error in flowErase(exit(host, phases[link], error)) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit, Failure == FailureExit {
    /// The finished flow. Traps unless every case of the phase enum names exactly one link, in
    /// the declared order, the acquires match the links', `.unsuperseded()` fits and at most one
    /// link claims a scope: a flow is
    /// checked once, when it is built.
    package func end() -> TypedFlow<M, Origin, Call> {
        // `fatalError`, so the message names the flow in a release build too.
        if let error = flowPhaseError(parts.phases, flow: parts.name) { fatalError(error) }
        if let error = flowScopeError(unsuperseded: parts.unsuperseded, claimsScope: parts.claims > 0, flow: parts.name) {
            fatalError(error)
        }
        if let error = flowClaimsError(claims: parts.claims, flow: parts.name) { fatalError(error) }
        if let error = flowAcquiresError(declared: parts.acquires, taken: parts.acquiredByLinks, flow: parts.name) { fatalError(error) }
        guard let onDrain = parts.onDrain, let onSuperseded = parts.onSuperseded,
              let onCancelled = parts.onCancelled, let onFailure = parts.onFailure else {
            fatalError("flow \(parts.name): an exit is missing")
        }
        return TypedFlow(definition: FlowDefinition(
            name: parts.name, links: parts.links, call: parts.call, hasCaller: parts.hasCaller,
            refusesDuringDrain: parts.refusesDuringDrain, commitLink: parts.commitLink, acquires: parts.acquires,
            onDrain: onDrain, onSuperseded: onSuperseded, onCancelled: onCancelled, onFailure: onFailure))
    }
}

/// A finished flow: the engine's definition, with the origin and the type it begins with.
package struct TypedFlow<M: FlowHost, Origin, Call: FlowValue>: Sendable {
    /// What the engine runs.
    package let definition: FlowDefinition<M>
}

/// A host's flows, built once and kept in its behavior: `definitions` is what
/// `FlowHost.flowDefinitions` returns, and `add` hands back each flow's start.
package struct FlowSet<M: FlowHost>: Sendable {
    package private(set) var definitions: [FlowDefinition<M>] = []
    package init() {}

    /// Adds `flow` and returns its start: the typed way to begin it. Each registration mints its
    /// own token, carried by the stored definition and by the start. A `FlowSet` is a value: a
    /// copy keeps the registrations made before it, whose starts stay valid in both copies, and
    /// what each copy adds afterwards is its own.
    package mutating func add<Origin, Call>(_ flow: TypedFlow<M, Origin, Call>) -> FlowStart<M, Origin, Call> {
        let token = FlowSetToken()
        var definition = flow.definition
        definition.owner = token
        definitions.append(definition)
        return FlowStart(index: definitions.count - 1, name: definition.name, owner: token)
    }
}

/// A flow's start in its host's `FlowSet`: it carries the flow's origin and the type it begins
/// with, so `flowBegin` takes a caller exactly for a caller's flow, and the flow's own call
/// type. A start is used with the set that made it, and is kept where the definitions are (the
/// behavior, built once): it is an index, the flow's name and its registration's token, not
/// model state. `flowBegin` checks that the host's definition at that index is the one this
/// start was made for (the same `add`), so a start handed to another set's host stops with both
/// flows named instead of beginning whichever flow sits at its index: also when the two flows
/// share index, origin, call type and name, and also for a copy of the set that added its own
/// flow at that index afterwards.
package struct FlowStart<M: FlowHost, Origin, Call: FlowValue>: Sendable {
    let index: Int
    let name: String
    let owner: FlowSetToken
}

/// What is wrong with a start used against the host's `definitions` (each with its name, and
/// whether it is the one the start was made for), or nil: the index is in range and that
/// definition is the start's own.
package func flowStartError(index: Int, name: String, definitions: [(name: String, sameAdd: Bool)]) -> String? {
    guard definitions.indices.contains(index) else {
        return "flow \(name): its start is at \(index), and the host has \(definitions.count) flows: a start is used with the set that made it"
    }
    if definitions[index].sameAdd { return nil }
    return "flow \(name): its start is at \(index), where the host has flow \(definitions[index].name) from another add: a start is used with the set that made it"
}

extension FlowHost {
    /// Begins a caller's flow for `caller` with `value`.
    package mutating func flowBegin<Call>(_ start: FlowStart<Self, FlowCaller, Call>, caller: InputID, value: Call, _ turn: inout Turn<Self>) {
        // D48: a recorded failure reads no definition; the begin below answers the failure.
        if !halted(resume: false) { checkStart(start.index, start.name, start.owner, turn.behavior) }
        flowBegin(start.index, caller: caller, value: value, &turn)
    }

    /// Begins a trigger's flow with `value`: nobody is answered.
    package mutating func flowBegin<Call>(_ start: FlowStart<Self, FlowTrigger, Call>, value: Call, _ turn: inout Turn<Self>) {
        if !halted(resume: false) { checkStart(start.index, start.name, start.owner, turn.behavior) }
        flowBegin(start.index, caller: nil, value: value, &turn)
    }

    /// A start from another set is the host's own wiring, not a value a worker sent: it stops
    /// the process, naming both flows, in a release build too (`fatalError` prints its message
    /// there; `preconditionFailure` doesn't).
    func checkStart(_ index: Int, _ name: String, _ owner: FlowSetToken, _ behavior: Behavior) {
        let definitions = Self.flowDefinitions(behavior)
        if definitions.indices.contains(index), definitions[index].owner === owner { return }
        // The list is built only for the message.
        let listed = definitions.map { (name: $0.name, sameAdd: $0.owner === owner) }
        fatalError(flowStartError(index: index, name: name, definitions: listed) ?? "flow \(name): its start doesn't fit the host's flows")
    }
}
