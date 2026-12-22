// #954 step 3: a flow's typed spelling (plan §3.1–§3.3). A method chain names each link by a
// string label and types each seam (5d-pre, §7.4: labels in place of a phase enum); `end()` lowers it to the engine's `FlowDefinition`,
// and the host begins it through its typed start (`FlowSet.add`).

/// What a gate hands on: its value, and whether it waited before it opened.
package struct Gated<Value: FlowValue>: FlowInstanceStamped {
    package var value: Value
    package var waited: Bool
    /// The instance the gate opened for (#1266), stamped by the engine as the gate opens: the
    /// next link's own instance, carried in the value it receives.
    package private(set) var instance: FlowInstanceID?
    package init(value: Value, waited: Bool) {
        self.value = value
        self.waited = waited
    }
    package func stamped(_ instance: FlowInstanceID) -> any FlowValue {
        var next = self
        next.instance = instance
        return next
    }
    package static func _plainDataCheck() {
        PlainDataCheck.field(Value?.none)
        PlainDataCheck.field(FlowInstanceID?.none)
    }
}

/// The cancel contract's commit point (D6): past the link that carries it the caller's cancel
/// isn't read, and no gate parks the caller.
package enum FlowCommit: Sendable { case cancelContract }

/// Whether a gate may park the caller on the barrier: only before the commit link. Past it the
/// wait's key is `Never`, so `.wait` can't be built.
package protocol FlowWaitPolicy { associatedtype Key }
package enum FlowCallerWaits<M: FlowHost>: FlowWaitPolicy { package typealias Key = M.BarrierKey }
/// Past the commit point nothing waits (handler-principles rule 6): the compiler's "has no
/// member" on a `.wait` key here is that rule.
package enum FlowNoWaits: FlowWaitPolicy { package typealias Key = Never }
/// A trigger flow past its commit link (#1736 §5.2): no gate, and no second commit link.
package enum FlowTriggerCommitted: FlowWaitPolicy { package typealias Key = Never }

/// A trigger flow's commit point (#1736 §5.2, the enabler of a conversation's replier): the link
/// whose apply owes the conversation's reply. A trigger has no caller, so no cancel contract:
/// `FlowCommit.cancelContract` is a caller flow's, and this is a trigger's, so neither flow can
/// spell the other's.
package enum FlowTriggerCommit: Sendable { case replies }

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
/// declares its requests (`run:`, what they ask and resolve to).
package struct FlowGate<M: FlowHost, Ask: Sendable, Resolved: Sendable, Next: FlowValue, Waits: FlowWaitPolicy> {
    enum Step {
        case open(Next)
        case wait(M.BarrierKey, Duration?)
        case waitUntil(M.BarrierKey, TurnInstant)
        case request(Ask, Duration?)
        case after(Duration)
    }
    let step: Step

    package static func open(_ value: Next) -> Self { .init(step: .open(value)) }
    /// Runs the gate again after `delay`: a re-check is deferred, never a loop in one step.
    package static func after(_ delay: Duration) -> Self { .init(step: .after(delay)) }
}

/// Only before the commit link (#1637 1b, P9): past it, and in a signal flow's steps, `.wait`
/// can't be spelled.
extension FlowGate where Waits == FlowCallerWaits<M> {
    /// Parks the caller on `key` until its release, or `timeout`.
    package static func wait(_ key: M.BarrierKey, timeout: Duration? = nil) -> Self { .init(step: .wait(key, timeout)) }
    /// Parks the caller on `key` until its release, or until `instant` on the core's clock: an
    /// absolute deadline, so a re-park (the gate run again after a release that leaves it short)
    /// keeps it, where `timeout:` takes a fresh budget at each park (#1291). An instant already
    /// passed expires the wait when it is filed.
    package static func wait(_ key: M.BarrierKey, until instant: TurnInstant) -> Self { .init(step: .waitUntil(key, instant)) }
}

extension FlowGate where Ask: FlowValue, Resolved: FlowValue {
    /// Files a request with `ask`, which the gate's `run` takes in the worker; the gate runs
    /// again with its result as the wake (`.result`).
    package static func request(_ ask: Ask, deadline: Duration? = nil) -> Self { .init(step: .request(ask, deadline)) }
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
struct FlowParts<M: FlowHost>: Sendable {
    var name: String
    /// What the flow begins with: the engine checks the host's value against it.
    var call: FlowTypeCheck?
    /// Whether the flow has a caller: the engine checks the begin against it.
    var hasCaller: Bool?
    /// Whether a begin on a draining land is refused (#1208); nil: the engine's default.
    var refusesDuringDrain: Bool?
    /// `runsDuringDrain(.everySeam)`: every seam skips the drain check (F5-core).
    var passesDrainSeams = false
    /// `.teardown()`: the host's teardown flow (F5-core).
    var isTeardown = false
    /// `repliesThroughHost()`: the commit's answers go to the host (plan §7.5).
    var repliesThroughHost = false
    var labels: [String] = []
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
    /// `.generation { … }` (#1266), erased.
    var generation: (@Sendable (M, any FlowValue) -> UInt64?)?
    /// #1637 PR 1b, `signalFlow(...)`: the signals' type (nil: a flow that takes none), the
    /// group function on the begin's value, the bound of an instance's queue, and whether every
    /// signal must arrive (plan §3.2, §3.2.1).
    var signal: FlowTypeCheck?
    var signalGroup: (@Sendable (any FlowValue) -> String)?
    var signalBound = FlowDefinition<M>.defaultSignalBound
    var signalsMustArrive = false

    func adding(_ label: String, _ link: FlowLink<M>, commits: Bool) -> Self {
        var next = self
        if commits { next.commitLink = links.count }
        next.labels.append(label)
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
    func mismatch<T>(_ label: String, _: T.Type) -> @Sendable (any FlowValue) -> String {
        let name = name
        return { value in "flow \(name): link \(label) got \(type(of: value)), its seam is \(T.self)" }
    }
}

/// What is wrong with a flow whose links carry `labels`, or nil: each label names one link. The
/// exits and `FlowHarness` find a link by its label, so two links under one label would be
/// ambiguous.
package func flowLabelError(_ labels: [String], flow: String) -> String? {
    var seen = Set<String>()
    let repeated = labels.filter { !seen.insert($0).inserted }
    if repeated.isEmpty { return nil }
    return "flow \(flow): its links are \(labels), and \(Array(Set(repeated)).sorted()) label more than one: each label names one link"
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

/// What is wrong with a host's teardown (`.teardown()`), or nil: it is `.unsuperseded()` (no
/// other instance may supersede it, and it claims no scope) and acquires nothing (a teardown
/// that fails the land must not wait on a resource another instance holds).
package func flowTeardownError(isTeardown: Bool, unsuperseded: Bool, acquires: [String], flow: String) -> String? {
    guard isTeardown else { return nil }
    if !unsuperseded { return "flow \(flow): .teardown() needs .unsuperseded()" }
    if !acquires.isEmpty { return "flow \(flow): .teardown() flow acquires \(acquires); a teardown acquires nothing" }
    return nil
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
/// flow("join", call: Call.self)   // in `extension Machine`
///     .validate("intake", yields: Admitted.self) { m, call in … } apply: { m, call, plan in … }
///     .gate("takeover", yields: Admitted.self, maxRuns: 2) { m, admitted, wake in … }
///     .prepare("join", resolving: Outputs.self, yields: Reply.self, commits: .cancelContract) { m, gated in ask }
///         run: { ask, worker in try await … } validate: { m, outputs in … } apply: { m, outputs, plan in … }
///     .onDrain { m, label in … } .onSuperseded { … } .onCancelled { … } .onFailure { … }
///     .end()
/// ```
package struct Flow<M: FlowHost, Origin, Call: FlowValue, Carried: FlowValue, Waits: FlowWaitPolicy, Signals: FlowSignalPolicy>: Sendable {
    var parts: FlowParts<M>

    /// How many of the links so far claim a scope (`supersedes:`): what `end()` checks (D46).
    package var claimingLinks: Int { parts.claims }
}

extension FlowHost {
    /// A flow started by a caller's `call` (5d-pre, §7.4 item 3): the one way to begin a chain.
    /// Inside the machine's extension the machine is inferred: `flow("join", call: Join.self)`.
    /// `name` is the stable name a record and a log use. A generic machine can't hold a
    /// `static let`, so its flow set is a `static func` or a computed property.
    package static func flow<Call: FlowValue>(_ name: String, call: Call.Type)
        -> Flow<Self, FlowCaller, Call, Call, FlowCallerWaits<Self>, FlowNoSignals> {
        Flow(parts: FlowParts(name: name, call: FlowTypeCheck(Call.self), hasCaller: true))
    }

    /// A flow started by a trigger, with no caller: nobody is answered and no gate parks a caller.
    /// Its one commit link, if any, owes (`commits: .replies`, #1736 §5.2): a conversation's
    /// replier owes its reply there. It declares `.uncancellable()` in place of `onCancelled`.
    package static func flow<Call: FlowValue>(_ name: String, trigger: Call.Type)
        -> Flow<Self, FlowTrigger, Call, Call, FlowNoWaits, FlowNoSignals> {
        Flow(parts: FlowParts(name: name, call: FlowTypeCheck(Call.self), hasCaller: false))
    }

    /// A caller's flow that takes signals of type `S` (#1637 PR 1b, plan §3.2.1, the
    /// maintainer's Q-1b-1 (c)): its steps have a second body, `onSignal`, and neither of a step's
    /// bodies can park the caller (§3.2.2). The signal settings sit here, where the signal type
    /// is declared:
    /// - `group`: the group an instance joins, from the begin's value, evaluated once at the
    ///   begin; the engine's index is keyed by the definition and the group.
    /// - `bound`: how many signals an instance may queue (at least 1, checked by `end()`); one
    ///   more ends it with `FlowError.signalBound`.
    /// - `mustArrive`: the first link is a step link and every other link comes after the last
    ///   step link, so a signal is never queued, only dropped after the end (checked by `end()`).
    package static func signalFlow<Call: FlowValue, S: FlowValue>(
        _ name: String, call: Call.Type, signal: S.Type, group: (@Sendable (Call) -> String)? = nil,
        bound: Int = FlowDefinition<Self>.defaultSignalBound, mustArrive: Bool = false
    ) -> Flow<Self, FlowCaller, Call, Call, FlowCallerWaits<Self>, FlowSignals<S>> {
        var parts = FlowParts<Self>(name: name, call: FlowTypeCheck(Call.self), hasCaller: true)
        parts.signal = FlowTypeCheck(S.self)
        if let group {
            let mismatch = parts.mismatch("group", Call.self)
            parts.signalGroup = { call in group(flowCast(call, mismatch)) }
        }
        parts.signalBound = bound
        parts.signalsMustArrive = mustArrive
        return Flow(parts: parts)
    }
}

extension Flow where Origin == FlowCaller, Waits == FlowCallerWaits<M> {
    /// The common first-wake gate (5d-pre, §7.4 item 5): parks the caller on `key` on its first
    /// run and opens with the same value once the wait is released. A `gate` with `maxRuns: 2`,
    /// so it adds no engine path: a timed-out wait doesn't wake it, and the instance ends with
    /// `FlowError.deadline` through `onFailure`, as for any gate's wait (§4.5).
    package func wait(
        _ label: String, key: @escaping @Sendable (M, Carried) -> M.BarrierKey, timeout: Duration? = nil
    ) -> Then<Gated<Carried>> {
        gate(label, yields: Carried.self, maxRuns: 2) { model, _, carried, wake in
            switch wake {
            case .first: return .wait(key(model, carried), timeout: timeout)
            case .released: return .open(carried)
            // A timed-out wait doesn't wake the gate (§4.5), and it files no request or timer.
            case .timer, .result: fatalError("flow \(label): a .wait gate woke by \(wake), not its release")
            }
        }
    }


    /// The commit link, as an `.apply`.
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, applyLink(label, apply), commits: true))
    }

    /// The commit link, as a `.validate`.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Carried, Plan) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, validateLink(label, supersedes, acquires, validate, apply), commits: true).claiming(supersedes != nil, acquiring: acquires))
    }

    /// The commit link, as a `.prepare`.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, prepareLink(label, deadline, runsIn, prepare, run, validate, apply), commits: true))
    }

    /// The commit link, as a `.prepare` that carries its worker's input by value (#1321).
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, carryingLink(label, deadline, runsIn, prepare, run, validate, apply), commits: true))
    }

    // The owing commit links (#546 B3-1c): the same four spellings, whose apply returns
    // `FlowOwing`, the next value with the commands the commit owes. A call site picks one by
    // what its apply returns; `FlowOwing` isn't a `FlowValue`, so no other link takes it.

    /// The owing commit link, as an `.apply`.
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, owingApplyLink(label, apply), commits: true))
    }

    /// The owing commit link, as a `.validate`.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Carried, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, owingValidateLink(label, supersedes, acquires, validate, apply), commits: true).claiming(supersedes != nil, acquiring: acquires))
    }

    /// The owing commit link, as a `.prepare`.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, owingPrepareLink(label, deadline, runsIn, prepare, run, validate, apply), commits: true))
    }

    /// The owing commit link, as a `.prepare` that carries its worker's input by value (#1321).
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        .init(parts: parts.adding(label, owingCarryingLink(label, deadline, runsIn, prepare, run, validate, apply), commits: true))
    }
}


extension Flow {
    package typealias Then<Next: FlowValue> = Flow<M, Origin, Call, Next, Waits, Signals>

    /// A link that only writes: its `apply` runs in the step that delivered its input.
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, applyLink(label, apply), commits: false))
    }

    /// A link that decides with no request: `validate` and `apply` run back to back, one segment.
    /// `supersedes`: the scope it claims when it accepts (once), read from its input; a refusal
    /// claims nothing (#1182). `acquires`: a name its
    /// `apply` takes, provisional until the step commits.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Carried, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, validateLink(label, supersedes, acquires, validate, apply), commits: false).claiming(supersedes != nil, acquiring: acquires))
    }

    /// A link with a request: `prepare` reads the model in the turn and returns the request's
    /// ask, `run` resolves it in the worker (5d-pre item 4), and its result (`Resolved`) reaches
    /// `validate` and `apply` in one segment, in the completion's step or, with
    /// `runsIn: .inputTurn`, in the land's input turn the result is appended as.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, prepareLink(label, deadline, runsIn, prepare, run, validate, apply), commits: false))
    }

    /// A link with a request that carries its worker's input by value (#1321): `prepare` returns
    /// the ask and a `Sendable` payload (`FlowAsk`), built in the turn; `run` gets both. The
    /// payload lives with the request, never in the record or the model, so a step that ends the
    /// instance before the worker starts can't take it away: the worker has it, its abandonment
    /// cancels it, and its late result is dropped as any stale seam's.
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, carryingLink(label, deadline, runsIn, prepare, run, validate, apply), commits: false))
    }

    /// A link with a request that may have nothing to resolve (#1417): `passingOn` runs first, in
    /// the turn, and returns the value for the next link when there is nothing to ask. Then the
    /// engine runs the next link in the same entry: no request, no worker, and this link's
    /// `validate` and `apply` don't run. It returns nil when the link asks, and `prepare` builds
    /// the request. `passingOn` takes the model and the carried value alone (no frame, so no
    /// side store): a decision replay can make again from the same inputs. A commit link can't
    /// pass on.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, skippableLink(label, deadline, runsIn, passingOn, { host, frame, carried in
            FlowFiling(prepare(host, frame, carried))
        }, run: eraseRun(label, run), validate, apply), commits: false))
    }

    /// `passingOn` (#1417), with the worker's input by value (#1321).
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, skippableLink(label, deadline, runsIn, passingOn, { host, frame, carried in
            let filing = prepare(host, frame, carried)
            return FlowFiling(filing.ask, payload: filing.payload)
        }, run: eraseRun(label, run), validate, apply), commits: false))
    }

    /// A link whose request may be known in the turn (#1424): `resolvedInTurn` runs first, in the
    /// turn, and returns the value the request would have brought back when there is nothing to
    /// ask. Then no request is filed and no worker runs, and this link's `validate` and `apply`
    /// run on that value: in this entry for a `.completion` link, in the land's input turn for an
    /// `.inputTurn` link (it keeps its place in the land's input order). It returns nil when the
    /// link asks, and `prepare` builds the request. Like `passingOn`, it takes the model and the
    /// carried value alone (no frame, so no side store). A commit link can't resolve in the turn.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, skippableLink(label, deadline, runsIn, passingOn: { _, _ -> Next? in nil }, resolvedInTurn: resolvedInTurn, { host, frame, carried in
            FlowFiling(prepare(host, frame, carried))
        }, run: eraseRun(label, run), validate, apply), commits: false))
    }

    /// `resolvedInTurn` (#1424), with the worker's input by value (#1321).
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, skippableLink(label, deadline, runsIn, passingOn: { _, _ -> Next? in nil }, resolvedInTurn: resolvedInTurn, { host, frame, carried in
            let filing = prepare(host, frame, carried)
            return FlowFiling(filing.ask, payload: filing.payload)
        }, run: eraseRun(label, run), validate, apply), commits: false))
    }

    /// Both decisions (#1417, #1424), in this order: `passingOn` skips the whole link, then
    /// `resolvedInTurn` skips only the request.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, skippableLink(label, deadline, runsIn, passingOn: passingOn, resolvedInTurn: resolvedInTurn, { host, frame, carried in
            FlowFiling(prepare(host, frame, carried))
        }, run: eraseRun(label, run), validate, apply), commits: false))
    }

    /// Both decisions (#1417, #1424), with the worker's input by value (#1321).
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> Then<Next> {
        .init(parts: parts.adding(label, skippableLink(label, deadline, runsIn, passingOn: passingOn, resolvedInTurn: resolvedInTurn, { host, frame, carried in
            let filing = prepare(host, frame, carried)
            return FlowFiling(filing.ask, payload: filing.payload)
        }, run: eraseRun(label, run), validate, apply), commits: false))
    }

    /// A gate: its body reads and returns `.open`, `.wait` or `.after`; it runs again after each
    /// wait or timer, up to `maxRuns` times, and is told why (`wake`). The next link gets the
    /// opened value and whether the gate waited.
    package func gate<Next: FlowValue>(
        _ label: String, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (M, borrowing M.Frame, Carried, FlowWake<Never>) -> FlowGate<M, Never, Never, Next, Waits>
    ) -> Then<Gated<Next>> {
        // `FlowTypeCheck(Never.self)` accepts no value, so the engine ends an instance whose
        // gate gets a result before this closure could run.
        .init(parts: parts.adding(label, gateLink(label, maxRuns, FlowTypeCheck(Never.self), nil, body) { _ in
            preconditionFailure("a gate that declares no `resolving:` files no request")
        }, commits: false))
    }

    /// A gate that files requests: its body returns `.request(ask)`, `run` resolves the ask in
    /// the worker (5d-pre item 4), and the result (`resolving:`) reaches the body as its wake,
    /// `.result`. The carried value stays the previous link's.
    package func gate<Ask: FlowValue, Resolved: FlowValue, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, maxRuns: Int = 8,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ body: @escaping @Sendable (M, borrowing M.Frame, Carried, FlowWake<Resolved>) -> FlowGate<M, Ask, Resolved, Next, Waits>
    ) -> Then<Gated<Next>> {
        let mismatch = parts.mismatch(label, Resolved.self)
        return .init(parts: parts.adding(label, gateLink(label, maxRuns, FlowTypeCheck(Resolved.self), eraseRun(label, run), body) { flowCast($0, mismatch) }, commits: false))
    }

    /// A typed `run`, erased for the engine: the ask is the link's own (`prepare`'s or the
    /// gate body's return), so the cast is the engine's invariant, like `flowCast`'s.
    func eraseRun<Ask: FlowValue, Resolved: FlowValue>(
        _ label: String, _ run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved
    ) -> FlowRun<M> {
        let mismatch = parts.mismatch(label, Ask.self)
        return { ask, worker in try await run(flowCast(ask, mismatch), worker) }
    }

    /// A typed `run` that takes its link's payload (#1321), erased for the engine. The payload is
    /// the one its link's `prepare` built, so a missing or mistyped one is an engine invariant
    /// broken; it stops the process by name, like `flowRun`'s other invariants. A payload is
    /// never nil on the wire: an optional `Payload` that is nil is carried as `Optional.none`
    /// inside the existential, so a lost payload (the existential itself nil) still stops here.
    /// The run gets the worker without its payload (`withoutPayload()`), so a worker it keeps
    /// past its request doesn't keep the payload alive.
    func eraseRun<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue>(
        _ label: String, _ run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved
    ) -> FlowRun<M> {
        let mismatch = parts.mismatch(label, Ask.self)
        let name = parts.name
        return { ask, worker in
            guard let carried = worker.payload, let payload = carried as? Payload else {
                let found = worker.payload.map { "\(type(of: $0))" } ?? "nil"
                fatalError("flow \(name) link \(label): its request's payload is \(found), not \(Payload.self)")
            }
            return try await run(flowCast(ask, mismatch), payload, worker.withoutPayload())
        }
    }

    func gateLink<Ask: Sendable, Resolved: Sendable, Next: FlowValue>(
        _ label: String, _ maxRuns: Int, _ resolves: FlowTypeCheck, _ run: FlowRun<M>?,
        _ body: @escaping @Sendable (M, borrowing M.Frame, Carried, FlowWake<Resolved>) -> FlowGate<M, Ask, Resolved, Next, Waits>,
        _ resolved: @escaping @Sendable (any FlowValue) -> Resolved
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .gate(label, maxRuns: maxRuns, resolves: resolves, run: run) { host, frame, erased, wake in
            let typed: FlowWake<Resolved> = switch wake {
            case .first: .first
            case .released: .released
            case .result(let value): .result(resolved(value))
            case .timer: .timer
            }
            switch body(host, frame, flowCast(erased, mismatch), typed).step {
            case .open(let next):
                return .open(Gated(value: next, waited: !wake.isFirst))
            case .wait(let key, let timeout):
                return .wait(key, timeout: timeout)
            case .waitUntil(let key, let instant):
                return .waitUntil(key, until: instant)
            case .request(let ask, let deadline):
                // `Ask` is a `FlowValue` wherever a `.request` can be built.
                guard let ask = ask as? any FlowValue else { preconditionFailure("a gate's ask is a FlowValue") }
                return .request(ask, deadline: deadline)
            case .after(let delay):
                return .after(delay)
            }
        }
    }

    /// A delay: the next link gets the same value in the timer's step, after the seam checks.
    package func after(_ label: String, delay: Duration) -> Self {
        .init(parts: parts.adding(label, .after(label, delay: delay), commits: false))
    }

    func applyLink<Next: FlowValue>(_ label: String, _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried) -> Next) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .apply(label) { host, frame, erased in FlowApplied(apply(&host, &frame, flowCast(erased, mismatch))) }
    }

    /// An owing commit link's `.apply` (#546 B3-1c): its value goes on, its owes to the engine.
    func owingApplyLink<Next: FlowValue>(
        _ label: String, _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .apply(label) { host, frame, erased in
            let owing = apply(&host, &frame, flowCast(erased, mismatch))
            return FlowApplied(owing.next, owes: owing.owes, endingKeys: owing.endingKeys)
        }
    }

    func validateLink<Plan: Sendable, Next: FlowValue>(
        _ label: String, _ supersedes: (@Sendable (Carried) -> FlowScope)?, _ acquires: String?,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried, Plan) -> Next
    ) -> FlowLink<M> {
        validateLink(label, supersedes, acquires,
                     FlowDecision(input: Carried.self, mismatch: parts.mismatch(label, Carried.self), validate: validate, apply: apply))
    }

    /// An owing commit link's `.validate` (#546 B3-1c).
    func owingValidateLink<Plan: Sendable, Next: FlowValue>(
        _ label: String, _ supersedes: (@Sendable (Carried) -> FlowScope)?, _ acquires: String?,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> FlowLink<M> {
        validateLink(label, supersedes, acquires,
                     FlowDecision(input: Carried.self, mismatch: parts.mismatch(label, Carried.self), validate: validate, owingApply: apply))
    }

    func validateLink(
        _ label: String, _ supersedes: (@Sendable (Carried) -> FlowScope)?, _ acquires: String?, _ decision: FlowDecision<M>
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        var scope: (@Sendable (any FlowValue) -> FlowScope)?
        if let supersedes { scope = { erased in supersedes(flowCast(erased, mismatch)) } }
        return .validate(label, supersedes: scope, acquires: acquires, decision: decision)
    }

    func prepareLink<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        _ run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> FlowLink<M> {
        prepareLink(label, deadline, runsIn, prepare, run,
                    FlowDecision(input: Resolved.self, mismatch: parts.mismatch(label, Resolved.self), validate: validate, apply: apply))
    }

    /// An owing commit link's `.prepare` (#546 B3-1c).
    func owingPrepareLink<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        _ run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> FlowLink<M> {
        prepareLink(label, deadline, runsIn, prepare, run,
                    FlowDecision(input: Resolved.self, mismatch: parts.mismatch(label, Resolved.self), validate: validate, owingApply: apply))
    }

    func prepareLink<Ask: FlowValue, Resolved: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        _ run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ decision: FlowDecision<M>
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .prepare(label, deadline: deadline, runsIn: runsIn,
                        files: { host, frame, erased in FlowFiling(prepare(host, frame, flowCast(erased, mismatch))) },
                        run: eraseRun(label, run), decision: decision)
    }

    /// A `.prepare` whose turn side may pass on (#1417): `passingOn` is decided first from the model and the
    /// carried value, `files` builds the request otherwise; both are typed on `Carried` and erased here.
    func skippableLink<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ passingOn: @escaping @Sendable (M, Carried) -> Next?,
        _ files: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowFiling,
        run: @escaping FlowRun<M>,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .prepare(label, deadline: deadline, runsIn: runsIn,
                        files: { host, frame, erased in
                            let carried: Carried = flowCast(erased, mismatch)
                            if let next = passingOn(host, carried) { return .passOn(next) }
                            return files(host, frame, carried)
                        },
                        run: run,
                        decision: FlowDecision(input: Resolved.self, mismatch: parts.mismatch(label, Resolved.self), validate: validate, apply: apply))
    }

    /// A `.prepare` whose turn side may pass on or resolve in the turn (#1424): `passingOn` first,
    /// then `resolvedInTurn`, then `files` builds the request; all typed on `Carried` and erased here.
    func skippableLink<Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        _ files: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowFiling,
        run: @escaping FlowRun<M>,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .prepare(label, deadline: deadline, runsIn: runsIn,
                        files: { host, frame, erased in
                            let carried: Carried = flowCast(erased, mismatch)
                            if let next = passingOn(host, carried) { return .passOn(next) }
                            if let resolved = resolvedInTurn(host, carried) { return .resolved(resolved) }
                            return files(host, frame, carried)
                        },
                        run: run,
                        decision: FlowDecision(input: Resolved.self, mismatch: parts.mismatch(label, Resolved.self), validate: validate, apply: apply))
    }

    func carryingLink<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        _ run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> Next
    ) -> FlowLink<M> {
        carryingLink(label, deadline, runsIn, prepare, run,
                     FlowDecision(input: Resolved.self, mismatch: parts.mismatch(label, Resolved.self), validate: validate, apply: apply))
    }

    /// An owing commit link's carrying `.prepare` (#546 B3-1c).
    func owingCarryingLink<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        _ run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> FlowLink<M> {
        carryingLink(label, deadline, runsIn, prepare, run,
                     FlowDecision(input: Resolved.self, mismatch: parts.mismatch(label, Resolved.self), validate: validate, owingApply: apply))
    }

    func carryingLink<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue>(
        _ label: String, _ deadline: Duration?, _ runsIn: FlowRunsIn,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        _ run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        _ decision: FlowDecision<M>
    ) -> FlowLink<M> {
        let mismatch = parts.mismatch(label, Carried.self)
        return .prepare(label, deadline: deadline, runsIn: runsIn,
                        files: { host, frame, erased in
                            let filing = prepare(host, frame, flowCast(erased, mismatch))
                            return FlowFiling(filing.ask, payload: filing.payload)
                        },
                        run: eraseRun(label, run), decision: decision)
    }

    /// The exits follow the last link: `Carried` is now the flow's reply.
    var ending: FlowEnding<M, Origin, Call, Carried, NoDrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit, Signals> { .init(parts: parts) }

    package func onDrain(_ exit: @escaping @Sendable (M, String) -> FlowExit<Carried>)
        -> FlowEnding<M, Origin, Call, Carried, DrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit, Signals> { ending.onDrain(exit) }
    package func onSuperseded(_ exit: @escaping @Sendable (M, String) -> FlowExit<Carried>)
        -> FlowEnding<M, Origin, Call, Carried, NoDrainExit, SupersededExit, NoCancelledExit, NoFailureExit, Signals> { ending.onSuperseded(exit) }
    package func unsuperseded()
        -> FlowEnding<M, Origin, Call, Carried, NoDrainExit, SupersededExit, NoCancelledExit, NoFailureExit, Signals> { ending.unsuperseded() }
    package func onFailure(_ exit: @escaping @Sendable (M, String, any Error) -> FlowExit<Carried>)
        -> FlowEnding<M, Origin, Call, Carried, NoDrainExit, NoSupersededExit, NoCancelledExit, FailureExit, Signals> { ending.onFailure(exit) }
}

/// A flow whose links are written: its exits, each required exactly once (plan §3.3), and its
/// acquires. `end()` exists only when all four exits are given.
package struct FlowEnding<M: FlowHost, Origin, Call: FlowValue, Reply: FlowValue, Drain, Superseded, Cancelled, Failure, Signals: FlowSignalPolicy>: Sendable {
    var parts: FlowParts<M>

    /// Declares what the flow's links acquire (`acquires:`). The engine releases what an
    /// instance's record acquired, on every exit; this list is the flow's statement of it, which
    /// `end()` checks both ways: a link's acquire that isn't declared here is refused, and so is
    /// a declared name no link acquires. A write an `.apply` makes on its own isn't an acquire.
    package func acquires(_ acquires: String...) -> Self {
        var next = self
        next.parts.acquires += acquires
        return next
    }

    /// Declares that the flow's commit answers go to its host (plan §7.5, rule 6): the entry
    /// returns them (`FlowEntryResult.handoffs`) and the host sends them after the calls the
    /// commit needs. `FlowSet.add` refuses it on a host without a frame, on a flow without a
    /// commit link, or with a link after the commit (`FlowDefinition.buildRefusal`).
    /// Fences the flow by a generation of its host's (#1266): `source` reads it from the model and
    /// the begin's call. The engine stamps it in the begin's step, and an instance whose value has
    /// moved ends with `FlowError.generationEnded` before its next link up to the commit, at its
    /// next wake, at a worker's act (any link: an act writes), or at the host's sweep
    /// (`flowEndStale`, in the step that moves it). Nil from `source`: unfenced.
    ///
    /// `source` is synchronous, model-only and pure: it runs under the tripwire as a link body
    /// does. The call carries the caller's intent and outside facts only; a value derived from
    /// machine state belongs in the model, where the source reads it at the begin's step.
    ///
    /// A worker's act refused for a moved generation makes its completion that error
    /// (`flowRun`), which ends the instance at its result's step, past the commit too; an act
    /// that ran reports its result as usual. A worker that acts more than once: a later act
    /// refused as stale ends the instance even after an earlier act of the same worker wrote.
    /// Those writes belong to the old generation, and the step that moved it owns them (its
    /// teardown undoes or keeps them); the flow doesn't report them. A host whose `perform` drops `flowRun`'s result
    /// (returns no input) loses that name: the nil ends the instance with `noResult` through
    /// `onFailure`, as #1207's path does.
    package func generation(_ source: @escaping @Sendable (M, Call) -> UInt64?) -> Self {
        var next = self
        let mismatch = parts.mismatch("generation", Call.self)
        next.parts.generation = { host, call in source(host, flowCast(call, mismatch)) }
        return next
    }

    package func repliesThroughHost() -> Self {
        var next = self
        next.parts.repliesThroughHost = true
        return next
    }

    /// Declares that the flow runs during a drain: a begin on a draining land runs link 0
    /// instead of exiting with `onDrain` (#1208). With `.begin`, the default, only the begin: a
    /// later seam of the flow still checks the drain (§4.2 check 2) and exits with `onDrain`
    /// there; the leave and the stop declare that. With `.everySeam`, no seam of the flow checks
    /// the drain: for the flow that carries the drain itself (F5-core). Without it, a flow begun
    /// with no caller (a trigger, or a handler begun with no caller) is refused on a draining
    /// land, and a caller's flow is left to the host's intake check.
    package func runsDuringDrain(_ scope: FlowDrainScope = .begin) -> Self {
        var next = self
        next.parts.refusesDuringDrain = false
        next.parts.passesDrainSeams = scope == .everySeam
        return next
    }

    /// Declares the host's teardown (F5-core): the flow that carries the land's end. It runs
    /// through the drain at every seam, and a recorded land failure doesn't halt it: its steps
    /// commit on a failed land while every other instance settles. Begun only by the host,
    /// with `flowBeginTeardown`; a host declares at most one.
    package func teardown() -> Self {
        var next = runsDuringDrain(.everySeam)
        next.parts.isTeardown = true
        return next
    }
}

extension FlowEnding where Drain == NoDrainExit {
    /// The land is draining: what the caller gets, by the label of the link the instance stopped at.
    package func onDrain(_ exit: @escaping @Sendable (M, String) -> FlowExit<Reply>)
        -> FlowEnding<M, Origin, Call, Reply, DrainExit, Superseded, Cancelled, Failure, Signals> {
        var parts = parts
        let labels = parts.labels
        parts.onDrain = { host, link in flowErase(exit(host, labels[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Superseded == NoSupersededExit {
    /// A newer instance claimed the scope.
    package func onSuperseded(_ exit: @escaping @Sendable (M, String) -> FlowExit<Reply>)
        -> FlowEnding<M, Origin, Call, Reply, Drain, SupersededExit, Cancelled, Failure, Signals> {
        var parts = parts
        let labels = parts.labels
        parts.onSuperseded = { host, link in flowErase(exit(host, labels[link])) }
        return .init(parts: parts)
    }
}

extension Flow where Origin == FlowCaller {
    package func onCancelled(_ exit: @escaping @Sendable (M, String) -> FlowExit<Carried>)
        -> FlowEnding<M, Origin, Call, Carried, NoDrainExit, NoSupersededExit, CancelledExit, NoFailureExit, Signals> { ending.onCancelled(exit) }
}

extension Flow where Origin == FlowTrigger {
    package func uncancellable()
        -> FlowEnding<M, Origin, Call, Carried, NoDrainExit, NoSupersededExit, CancelledExit, NoFailureExit, Signals> { ending.uncancellable() }
}

extension FlowEnding where Superseded == NoSupersededExit {
    /// The flow has no scope, so nothing supersedes it: in place of `onSuperseded`. `end()`
    /// refuses it on a flow with a link that claims one.
    package func unsuperseded() -> FlowEnding<M, Origin, Call, Reply, Drain, SupersededExit, Cancelled, Failure, Signals> {
        var parts = parts
        parts.unsuperseded = true
        // Never run: with no scope the seam's fence check has nothing to read.
        parts.onSuperseded = { _, _ in .failed(FlowError.landClosed(at: nil)) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Cancelled == NoCancelledExit, Origin == FlowTrigger {
    /// The flow has no caller, so nothing cancels it: in place of `onCancelled`.
    package func uncancellable() -> FlowEnding<M, Origin, Call, Reply, Drain, Superseded, CancelledExit, Failure, Signals> {
        var parts = parts
        // Never run: a cancel is a caller's.
        parts.onCancelled = { _, _ in .failed(CancellationError()) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Cancelled == NoCancelledExit, Origin == FlowCaller {
    /// The caller cancelled, before the commit link.
    package func onCancelled(_ exit: @escaping @Sendable (M, String) -> FlowExit<Reply>)
        -> FlowEnding<M, Origin, Call, Reply, Drain, Superseded, CancelledExit, Failure, Signals> {
        var parts = parts
        let labels = parts.labels
        parts.onCancelled = { host, link in flowErase(exit(host, labels[link])) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Failure == NoFailureExit {
    /// A request failed, a `validate` refused, or a deadline or a gate's bound ran out.
    package func onFailure(_ exit: @escaping @Sendable (M, String, any Error) -> FlowExit<Reply>)
        -> FlowEnding<M, Origin, Call, Reply, Drain, Superseded, Cancelled, FailureExit, Signals> {
        var parts = parts
        let labels = parts.labels
        parts.onFailure = { host, link, error in flowErase(exit(host, labels[link], error)) }
        return .init(parts: parts)
    }
}

extension FlowEnding where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit, Failure == FailureExit {
    /// The finished flow's definition, for both kinds of `end()`. Traps unless each label names
    /// one link, the acquires match the links', `.unsuperseded()` fits, at most one link claims a
    /// scope, and a signal flow's bound and `mustArrive` layout hold: a flow is checked once,
    /// when it is built.
    func assembled() -> FlowDefinition<M> {
        // `fatalError`, so the message names the flow in a release build too.
        if parts.links.isEmpty { fatalError("flow \(parts.name): it has no link: a flow begins with its first link") }
        if let error = flowLabelError(parts.labels, flow: parts.name) { fatalError(error) }
        if let error = flowScopeError(unsuperseded: parts.unsuperseded, claimsScope: parts.claims > 0, flow: parts.name) {
            fatalError(error)
        }
        if let error = flowClaimsError(claims: parts.claims, flow: parts.name) { fatalError(error) }
        if let error = flowTeardownError(isTeardown: parts.isTeardown, unsuperseded: parts.unsuperseded,
                                         acquires: parts.acquires, flow: parts.name) { fatalError(error) }
        if let error = flowAcquiresError(declared: parts.acquires, taken: parts.acquiredByLinks, flow: parts.name) { fatalError(error) }
        guard let onDrain = parts.onDrain, let onSuperseded = parts.onSuperseded,
              let onCancelled = parts.onCancelled, let onFailure = parts.onFailure else {
            fatalError("flow \(parts.name): an exit is missing")
        }
        let definition = FlowDefinition(
            name: parts.name, links: parts.links, call: parts.call, hasCaller: parts.hasCaller,
            refusesDuringDrain: parts.refusesDuringDrain, passesDrainSeams: parts.passesDrainSeams,
            isTeardown: parts.isTeardown,
            commitLink: parts.commitLink, acquires: parts.acquires,
            repliesThroughHost: parts.repliesThroughHost,
            onDrain: onDrain, onSuperseded: onSuperseded, onCancelled: onCancelled, onFailure: onFailure,
            generation: parts.generation,
            signal: parts.signal, signalGroup: parts.signalGroup, signalBound: parts.signalBound,
            signalsMustArrive: parts.signalsMustArrive)
        // #1637 PR 1b: the signal bound and `mustArrive`'s layout, refused here as the other
        // build checks are, so no refused signal definition exists (`buildRefusal` names the same
        // for a hand-built one).
        if let refusal = definition.signalRefusal { fatalError("flow \(refusal)") }
        // #1637 0c (C4): a step after a `.cancelContract` commit link, for every flow (rule 6).
        if let refusal = definition.stepAfterCommitRefusal { fatalError("flow \(refusal)") }
        return definition
    }
}

extension FlowEnding where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit, Failure == FailureExit,
    Signals == FlowNoSignals {
    /// The finished flow (see `assembled()` for what it checks).
    package func end() -> TypedFlow<M, Origin, Call> { TypedFlow(definition: assembled()) }
}

extension FlowEnding where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit, Failure == FailureExit,
    Signals: FlowTakesSignals {
    /// The finished signal flow (#1637 PR 1b): its type carries the signals' type, which the
    /// flow's start and the typed signal entries take.
    package func end() -> TypedSignalFlow<M, Origin, Call, Signals.Signal> { TypedSignalFlow(definition: assembled()) }
}

/// A finished flow: the engine's definition, with the origin and the type it begins with.
package struct TypedFlow<M: FlowHost, Origin, Call: FlowValue>: Sendable {
    /// What the engine runs.
    package let definition: FlowDefinition<M>
}

/// A finished flow that takes signals of type `Signal` (#1637 PR 1b, `signalFlow(...)`).
package struct TypedSignalFlow<M: FlowHost, Origin, Call: FlowValue, Signal: FlowValue>: Sendable {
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
        if let refusal = definition.buildRefusal { preconditionFailure("#954 F: \(refusal)") }
        definition.owner = token
        definitions.append(definition)
        return FlowStart(index: definitions.count - 1, name: definition.name, owner: token)
    }

    /// Adds a signal flow (#1637 PR 1b) and returns its start, which also signals it. Its
    /// definition's refusal is read as `add`'s for a plain flow (a hand-built definition's).
    package mutating func add<Origin, Call, Signal>(_ flow: TypedSignalFlow<M, Origin, Call, Signal>) -> FlowSignalStart<M, Origin, Call, Signal> {
        FlowSignalStart(start: add(TypedFlow<M, Origin, Call>(definition: flow.definition)))
    }
}

/// A signal flow's start (#1637 PR 1b): `start` begins it, as a plain flow's start does, and
/// the typed `flowSignal` entries take it with a signal of its type.
package struct FlowSignalStart<M: FlowHost, Origin, Call: FlowValue, Signal: FlowValue>: Sendable {
    package let start: FlowStart<M, Origin, Call>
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
    /// The definition's index: what a host's `flowBeginTarget(for:)` names for an input that
    /// begins this flow (#1266).
    package let index: Int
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
    /// Begins a caller's flow for `caller` with `value`, in the host's frame. Returns the
    /// commit answers a `repliesThroughHost` flow hands to the host (plan §7.5).
    @discardableResult
    package mutating func flowBegin<Call>(
        _ start: FlowStart<Self, FlowCaller, Call>, caller: InputID, value: Call, _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        // D48: a recorded failure reads no definition; the begin below answers the failure.
        if !halted(resume: false) { checkStart(start.index, start.name, start.owner, turn.behavior) }
        return flowBegin(start.index, caller: caller, value: value, &frame, &turn)
    }

    /// Begins a trigger's flow with `value`, in the host's frame: nobody is answered, so
    /// nothing is handed off; the result is the entry's, for one shape with the caller's.
    @discardableResult
    package mutating func flowBegin<Call>(
        _ start: FlowStart<Self, FlowTrigger, Call>, value: Call, _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        if !halted(resume: false) { checkStart(start.index, start.name, start.owner, turn.behavior) }
        return flowBegin(start.index, caller: nil, value: value, &frame, &turn)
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

extension FlowHost {
    /// Signals `instance` of the start's flow with `signal` (#1637 PR 1b). An instance of
    /// another definition is refused and counted (`signalsRefused`), never delivered.
    @discardableResult
    package mutating func flowSignal<Origin, Call, Signal>(
        _ start: FlowSignalStart<Self, Origin, Call, Signal>, instance: FlowInstanceID, _ signal: Signal,
        _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        // A failed or ended core reads no definition (D48): the entry below returns at once.
        if !halted(resume: false), !turn.core.rt.ended { checkStart(start.start.index, start.start.name, start.start.owner, turn.behavior) }
        return flowSignal([instance], signal, definition: start.start.index, &frame, &turn)
    }

    /// Signals every live instance of the start's flow in `group`, in instance order (#1637 PR 1b).
    @discardableResult
    package mutating func flowSignal<Origin, Call, Signal>(
        _ start: FlowSignalStart<Self, Origin, Call, Signal>, group: String, _ signal: Signal,
        _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        // A failed or ended core reads no definition (D48): the entry below returns at once.
        if !halted(resume: false), !turn.core.rt.ended { checkStart(start.start.index, start.start.name, start.start.owner, turn.behavior) }
        return flowSignal(definition: start.start.index, group: group, signal, &frame, &turn)
    }
}

/// A frameless host's typed begins (plan §7.5).
extension FlowHost where Frame == FlowNoFrame {
    /// `flowSignal(_:instance:_:_:_:)` for a frameless host.
    @discardableResult
    package mutating func flowSignal<Origin, Call, Signal>(
        _ start: FlowSignalStart<Self, Origin, Call, Signal>, instance: FlowInstanceID, _ signal: Signal, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowSignal(start, instance: instance, signal, &frame, &turn)
    }

    /// `flowSignal(_:group:_:_:_:)` for a frameless host.
    @discardableResult
    package mutating func flowSignal<Origin, Call, Signal>(
        _ start: FlowSignalStart<Self, Origin, Call, Signal>, group: String, _ signal: Signal, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowSignal(start, group: group, signal, &frame, &turn)
    }

    /// Begins a caller's flow for `caller` with `value`.
    @discardableResult
    package mutating func flowBegin<Call>(_ start: FlowStart<Self, FlowCaller, Call>, caller: InputID, value: Call, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBegin(start, caller: caller, value: value, &frame, &turn)
    }

    /// Begins a trigger's flow with `value`: nobody is answered.
    @discardableResult
    package mutating func flowBegin<Call>(_ start: FlowStart<Self, FlowTrigger, Call>, value: Call, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBegin(start, value: value, &frame, &turn)
    }
}

/// A frameless host's commit links (plan §7.5): the closures take the model alone.
extension Flow where Origin == FlowCaller, Waits == FlowCallerWaits<M>, M.Frame == FlowNoFrame {
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        _ apply: @escaping @Sendable (inout M, Carried) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.apply(label, yields: yields, commits: commits) { host, _, carried in apply(&host, carried) }
    }

    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.validate(
            label, yields: yields, commits: commits, supersedes: supersedes, acquires: acquires,
            { host, _, carried in validate(host, carried) },
            apply: { host, _, carried, plan in apply(&host, carried, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.prepare(
            label, resolving: resolving, yields: yields, commits: commits, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.prepare(
            label, resolving: resolving, yields: yields, carrying: carrying, commits: commits, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    // The owing commit links (#546 B3-1c), frameless.

    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        _ apply: @escaping @Sendable (inout M, Carried) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.apply(label, yields: yields, commits: commits) { host, _, carried in apply(&host, carried) }
    }

    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.validate(
            label, yields: yields, commits: commits, supersedes: supersedes, acquires: acquires,
            { host, _, carried in validate(host, carried) },
            apply: { host, _, carried, plan in apply(&host, carried, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.prepare(
            label, resolving: resolving, yields: yields, commits: commits, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type, commits: FlowCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowNoWaits, Signals> {
        self.prepare(
            label, resolving: resolving, yields: yields, carrying: carrying, commits: commits, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }
}

/// A frameless host's links (plan §7.5): the closures take the model alone.
extension Flow where M.Frame == FlowNoFrame {
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type,
        _ apply: @escaping @Sendable (inout M, Carried) -> Next
    ) -> Then<Next> {
        self.apply(label, yields: yields) { host, _, carried in apply(&host, carried) }
    }

    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> Next
    ) -> Then<Next> {
        self.validate(
            label, yields: yields, supersedes: supersedes, acquires: acquires,
            { host, _, carried in validate(host, carried) },
            apply: { host, _, carried, plan in apply(&host, carried, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        beforeRun: (@Sendable () async -> Void)? = nil,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        // The join ledger can hold its worker after the lane grant in either build.
        // Other links use their original run closure without an extra async call.
        let execute: @Sendable (Ask, FlowWorker<M>) async throws -> Resolved
        if let beforeRun {
            execute = { ask, worker in
                await beforeRun()
                return try await run(ask, worker)
            }
        } else {
            execute = run
        }
        return self.prepare(
            label, resolving: resolving, yields: yields, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: execute,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        self.prepare(
            label, resolving: resolving, yields: yields, carrying: carrying, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        self.prepare(
            label, resolving: resolving, yields: yields, passingOn: passingOn, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        self.prepare(
            label, resolving: resolving, yields: yields, carrying: carrying, passingOn: passingOn, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        self.prepare(
            label, resolving: resolving, yields: yields, resolvedInTurn: resolvedInTurn, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        self.prepare(
            label, resolving: resolving, yields: yields, carrying: carrying, resolvedInTurn: resolvedInTurn, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type,
        passingOn: @escaping @Sendable (M, Carried) -> Next?,
        resolvedInTurn: @escaping @Sendable (M, Carried) -> Resolved?,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> Next
    ) -> Then<Next> {
        self.prepare(
            label, resolving: resolving, yields: yields, passingOn: passingOn, resolvedInTurn: resolvedInTurn, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func gate<Next: FlowValue>(
        _ label: String, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (M, Carried, FlowWake<Never>) -> FlowGate<M, Never, Never, Next, Waits>
    ) -> Then<Gated<Next>> {
        gate(label, yields: yields, maxRuns: maxRuns) { host, _, carried, wake in body(host, carried, wake) }
    }

    package func gate<Ask: FlowValue, Resolved: FlowValue, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, maxRuns: Int = 8,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ body: @escaping @Sendable (M, Carried, FlowWake<Resolved>) -> FlowGate<M, Ask, Resolved, Next, Waits>
    ) -> Then<Gated<Next>> {
        gate(label, resolving: resolving, yields: yields, maxRuns: maxRuns, run: run) { host, _, carried, wake in
            body(host, carried, wake)
        }
    }
}

// #1736 §5.2: a trigger flow's owing commit link, in the four spellings. A conversation's
// replier (a trigger begun with a reply token) owes its reply here; the engine owes the
// terminal reply on any other exit (§5.4 tier 1). Only an owing overload exists: a trigger's
// commit has no caller to answer, so its point is what it owes.
extension Flow where Origin == FlowTrigger, Waits == FlowNoWaits {
    /// The owing commit link, as an `.apply`.
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowTriggerCommit,
        _ apply: @escaping @Sendable (inout M, inout M.Frame, Carried) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        .init(parts: parts.adding(label, owingApplyLink(label, apply), commits: true))
    }

    /// The owing commit link, as a `.validate`.
    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowTriggerCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Carried, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        .init(parts: parts.adding(label, owingValidateLink(label, supersedes, acquires, validate, apply), commits: true).claiming(supersedes != nil, acquiring: acquires))
    }

    /// The owing commit link, as a `.prepare`.
    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, commits: FlowTriggerCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        .init(parts: parts.adding(label, owingPrepareLink(label, deadline, runsIn, prepare, run, validate, apply), commits: true))
    }

    /// The owing commit link, as a `.prepare` that carries its worker's input by value.
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type, commits: FlowTriggerCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, borrowing M.Frame, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        .init(parts: parts.adding(label, owingCarryingLink(label, deadline, runsIn, prepare, run, validate, apply), commits: true))
    }
}

/// A frameless host's trigger commit links (#1736 §5.2): the closures take the model alone.
extension Flow where Origin == FlowTrigger, Waits == FlowNoWaits, M.Frame == FlowNoFrame {
    package func apply<Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowTriggerCommit,
        _ apply: @escaping @Sendable (inout M, Carried) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        self.apply(label, yields: yields, commits: commits) { host, _, carried in apply(&host, carried) }
    }

    package func validate<Plan: Sendable, Next: FlowValue>(
        _ label: String, yields: Next.Type, commits: FlowTriggerCommit,
        supersedes: (@Sendable (Carried) -> FlowScope)? = nil, acquires: String? = nil,
        _ validate: @escaping @Sendable (M, Carried) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Carried, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        self.validate(
            label, yields: yields, commits: commits, supersedes: supersedes, acquires: acquires,
            { host, _, carried in validate(host, carried) },
            apply: { host, _, carried, plan in apply(&host, carried, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, commits: FlowTriggerCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> Ask,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        self.prepare(
            label, resolving: resolving, yields: yields, commits: commits, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }

    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type, commits: FlowTriggerCommit,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: @escaping @Sendable (M, Resolved) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Resolved, Plan) -> FlowOwing<Next, M.Owed, M.Key>
    ) -> Flow<M, Origin, Call, Next, FlowTriggerCommitted, Signals> {
        self.prepare(
            label, resolving: resolving, yields: yields, carrying: carrying, commits: commits, deadline: deadline, runsIn: runsIn,
            { host, _, carried in prepare(host, carried) }, run: run,
            validate: { host, _, resolved in validate(host, resolved) },
            apply: { host, _, resolved, plan in apply(&host, resolved, plan) }
        )
    }
}

/// A conversation replier's typed begins (#1736 §5.4, #1741 S3): a trigger's or a caller's flow
/// begun for a request, owing the reply for its token (#1746 §6.2: a caller's flow has two
/// entrances, the call and the conversation). A conversation's instance has no cancel of its
/// own (`onCancelled` never runs for it): its cancel is a message of its own, such as the
/// attempt's end. A definition with a step link refuses a conversation at the begin
/// (`FlowError.conversationThroughStep`).
extension ConversationReplier {
    /// Begins a caller's flow for a conversation's request (#1746 §6.2), in the host's frame.
    @discardableResult
    package mutating func flowBegin<Call>(
        _ start: FlowStart<Self, FlowCaller, Call>, replyToken: UInt64, value: Call, _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        if !halted(resume: false) { checkStart(start.index, start.name, start.owner, turn.behavior) }
        return flowBegin(start.index, replyToken: replyToken, value: value, &frame, &turn)
    }

    /// Begins a trigger's flow for a conversation's request (#1736 §5.4), in the host's frame:
    /// the instance owes the reply for `replyToken`, from its commit or, on any other exit the
    /// engine makes, as the terminal reply.
    @discardableResult
    package mutating func flowBegin<Call>(
        _ start: FlowStart<Self, FlowTrigger, Call>, replyToken: UInt64, value: Call, _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        if !halted(resume: false) { checkStart(start.index, start.name, start.owner, turn.behavior) }
        return flowBegin(start.index, replyToken: replyToken, value: value, &frame, &turn)
    }
}

extension ConversationReplier where Frame == FlowNoFrame {
    /// `flowBegin(_:replyToken:value:_:_:)` for a frameless host.
    @discardableResult
    package mutating func flowBegin<Call>(_ start: FlowStart<Self, FlowTrigger, Call>, replyToken: UInt64, value: Call, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBegin(start, replyToken: replyToken, value: value, &frame, &turn)
    }

    /// `flowBegin(_:replyToken:value:_:_:)` for a caller's start on a frameless host.
    @discardableResult
    package mutating func flowBegin<Call>(_ start: FlowStart<Self, FlowCaller, Call>, replyToken: UInt64, value: Call, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBegin(start, replyToken: replyToken, value: value, &frame, &turn)
    }
}
