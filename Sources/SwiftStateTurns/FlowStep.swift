// The step link's values (#1637, plan `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md`
// §3.1): what a step body is told, and what it returns.
//
// A step link runs its body once per wake, in one segment, under the deciding tripwire. The
// body gets the current model (`inout`), the host's frame, and a `FlowStep`: the instance, the
// begin's value (read-only), the wake, the clock sample, and the caller's answer token while the
// caller is unanswered. It returns a `FlowStepNext`: what the instance does next (`then`), and
// optionally the caller's answer and the host effects it owes. Nothing carries from one round to
// the next except the model (Q1).

/// A value that only moves (§3.4, D5): no decision can read it or test its presence. A step
/// moves it into a request (`FlowStepNext.request(_:payload:…)`) or drops it. Replay backs it
/// with an empty value, so nothing the turn decides may depend on it.
package struct FlowOpaquePayload: ~Copyable, Sendable {
    let value: (any Sendable)?
    init(_ value: (any Sendable)?) { self.value = value }
    /// An empty payload: what a wake carries when its event brought none.
    package static var empty: FlowOpaquePayload { FlowOpaquePayload(nil) }
}

/// The caller's answer, made once from the token (`FlowAnswerToken.reply(_:)`). Only the engine
/// reads it.
package struct FlowReply: ~Copyable, Sendable {
    let instance: FlowInstanceID
    let value: any FlowValue
}

/// The right to answer the instance's caller, present in a step only while the caller is
/// unanswered (Q2). `reply(_:)` consumes it, so a second answer in one round doesn't compile;
/// a round that drops it unused leaves the caller unanswered, and the next round gets a token
/// again ("drop = not yet", never "answered nil"). The body gets it as its own parameter:
///
///     { model, frame, step, wake, answer in
///         …
///         if let token = consume answer { return .exit(.done(v), answer: token.reply(v)) }
///
/// Only the engine makes one.
package struct FlowAnswerToken: ~Copyable, Sendable {
    let instance: FlowInstanceID
    init(instance: FlowInstanceID) { self.instance = instance }
    package consuming func reply(_ value: any FlowValue) -> FlowReply { FlowReply(instance: instance, value: value) }
}

/// Why a step body runs (erased; a typed step gets `FlowStepWake`'s typed form).
/// `.failure` comes only to a link declared with `failures: true`; a deadline still takes
/// `onFailure`. `.signal` is #1637 PR 1b's.
package enum FlowStepWake<Resolved: Sendable, Signal: Sendable>: ~Copyable {
    /// The link's first run, with the begin's payload (§3.4; G1, #1321).
    case first(payload: FlowOpaquePayload)
    /// The link's request succeeded, with its result and the result's payload (G2 (a)).
    case result(Resolved, payload: FlowOpaquePayload)
    /// The link's request failed (`failures: true` only).
    case failure(any Error)
    /// The instance's timer fired.
    case timer
    /// The instance's wait was released.
    case released
    /// A signal (PR 1b).
    case signal(Signal)

    /// The wake's kind, copyable: a body groups cases by it without consuming the wake (a
    /// `case .a, .b:` label isn't implemented for a noncopyable subject).
    package var kind: FlowStepWakeKind {
        switch self {
        case .first: .first
        case .result: .result
        case .failure: .failure
        case .timer: .timer
        case .released: .released
        case .signal: .signal
        }
    }
}

package enum FlowStepWakeKind: Sendable, Equatable { case first, result, failure, timer, released, signal }

/// What a step body is told besides its wake and its answer token, which come as their own
/// `consuming` parameters: a host in another module can then consume each whole, where a
/// partial consumption of one noncopyable step hits a 6.4 compiler bug in a closure with
/// inferred parameters (#1637 P6). No carried value (Q1): a round reads the model.
package struct FlowStep {
    package let instance: FlowInstanceID
    /// The begin's value, as the begin left it.
    package let call: any FlowValue
    /// Reads the batch's clock sample (the core's segment clock).
    let clock: () -> TurnInstant
    /// The batch's clock sample, read on first use: a round that never reads it samples no
    /// clock (D27), and a replay serves it from the record. Valid only during its round: a copy
    /// kept past the body reads a later segment's clock.
    package var now: TurnInstant { clock() }
}

extension FlowStep {
    /// `FlowHarness`'s step (#1637): one instance, at instant zero. Harness-only, as
    /// `FlowAnswerToken.harness()` (`HarnessOnlyLintTests`).
    package init(harnessCall call: any FlowValue) {
        self.init(instance: FlowInstanceID(raw: 1), call: call, clock: { TurnInstant(nanoseconds: 0) })
    }
}

extension FlowAnswerToken {
    /// `FlowHarness`'s token, for its one unanswered caller (#1637). Package, because the harness
    /// is another module (`@_spi` needs a public declaration); `HarnessOnlyLintTests` keeps every
    /// call to it under `Sources/SwiftStateTurnsTesting`.
    package static func harness() -> FlowAnswerToken { FlowAnswerToken(instance: FlowInstanceID(raw: 1)) }
}

extension FlowReply {
    /// The answered value, for `FlowHarness` (#1637).
    package var harnessValue: any FlowValue { value }
}

/// The instance's timer after a round.
package enum FlowTimerChange: Sendable, Equatable {
    /// Leave it as it is (armed or not).
    case keep
    /// Arm it for an instant (a timer already armed is replaced).
    case rearm(TurnInstant)
    /// Disarm it.
    case clear
}

/// How a step's instance ends.
package enum FlowStepEnd: Sendable {
    /// Done: the flow's value (the caller's answer, if still unanswered).
    case done(any FlowValue)
    /// Failed: `onFailure` answers it.
    case failed(any Error)
}

/// What the instance does after a round (erased).
package enum FlowStepThen<M: FlowHost>: ~Copyable {
    /// Files a request (its ask, its payload) and sets the timer. A request still in flight is
    /// retired first: its worker is cancelled and its result comes back late.
    case request(any FlowValue, payload: FlowOpaquePayload, deadline: Duration?, timer: FlowTimerChange)
    /// Leaves the request in flight. Refused after the in-flight request's own result or
    /// failure (the request is done): `.idle` is the spelling there.
    case keep(timer: FlowTimerChange)
    /// No request out: one still in flight is retired. The instance waits for its timer (or a
    /// signal, PR 1b, or its end).
    case idle(timer: FlowTimerChange)
    /// Parks the caller on a barrier key until its release or `timeout`. A request in flight is
    /// retired and the timer cleared.
    case wait(M.BarrierKey, timeout: Duration?)
    /// On to the next link with this value: a request in flight is retired and the timer
    /// cleared (P6).
    case open(any FlowValue)
    /// The instance ends. A request in flight is retired with its key.
    case exit(FlowStepEnd)
    /// The instance ends, and `ask` is filed and ended in this step (P20, E1): its worker
    /// launches cancelled. The engine answers a still-unanswered caller with the exit's value,
    /// so a round that abandons takes no answer token.
    case exitAbandoning(FlowStepEnd, ask: any FlowValue, payload: FlowOpaquePayload, deadline: Duration?)
}

/// A `then`'s case without its payload, read without consuming it: the engine checks the round
/// against it before it stages the answer.
enum FlowStepThenShape { case request, keep, idle, wait, open, exit, exitAbandoning }

extension FlowStepThen where M: FlowHost {
    var shape: FlowStepThenShape {
        switch self {
        case .request: .request
        case .keep: .keep
        case .idle: .idle
        case .wait: .wait
        case .open: .open
        case .exit: .exit
        case .exitAbandoning: .exitAbandoning
        }
    }
}

/// What a round returns: `then`, plus the caller's answer and the host effects it owes. An
/// answer can ride on any round but `.wait`, which parks the caller an answer would release
/// (Temporal's, gen_statem's reply on any transition); the owed effects run in the host, in this
/// step, after the final check.
package struct FlowStepNext<M: FlowHost>: ~Copyable {
    package var then: FlowStepThen<M>
    /// Set only through the initializer and the statics, which the engine validates against
    /// `then` before it stages anything (a `.wait` takes none).
    package internal(set) var answer: FlowReply?

    /// Whether the round answers (read without consuming).
    var hasAnswer: Bool {
        switch answer {
        case .some: true
        case .none: false
        }
    }
    package var owes: [M.Owed]
    /// The core keys the round's commit ends (#1679), staged with its `owes`: ended through
    /// `Turn.end` in the commit's step, after its final check; a settled step drops them.
    package var endingKeys: [M.Key] = []

    package init(_ then: consuming FlowStepThen<M>, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) {
        self.then = then
        self.answer = answer
        self.owes = owes
    }

    package static func request(_ ask: any FlowValue, payload: consuming FlowOpaquePayload = .empty, deadline: Duration? = nil,
                                timer: FlowTimerChange = .keep, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.request(ask, payload: payload, deadline: deadline, timer: timer), answer: answer, owes: owes)
    }
    package static func keep(timer: FlowTimerChange = .keep, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.keep(timer: timer), answer: answer, owes: owes)
    }
    package static func idle(timer: FlowTimerChange = .keep, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.idle(timer: timer), answer: answer, owes: owes)
    }
    /// Parks the caller, so it takes no answer: a round that answers and parks can't be written.
    package static func wait(_ key: M.BarrierKey, timeout: Duration? = nil, owes: [M.Owed] = []) -> Self {
        Self(.wait(key, timeout: timeout), owes: owes)
    }
    package static func open(_ value: any FlowValue, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.open(value), answer: answer, owes: owes)
    }
    package static func exit(_ end: FlowStepEnd, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.exit(end), answer: answer, owes: owes)
    }
    /// No answer token here: the engine answers a still-unanswered caller with the exit's value.
    package static func exit(_ end: FlowStepEnd, abandoning ask: any FlowValue, payload: consuming FlowOpaquePayload = .empty,
                             deadline: Duration? = nil, owes: [M.Owed] = []) -> Self {
        Self(.exitAbandoning(end, ask: ask, payload: payload, deadline: deadline), owes: owes)
    }
}

/// A round's outcome, copyable, for `FlowHarness` (#1637): the harness lives in another module,
/// which can't partially consume a `FlowStepNext`.
package struct FlowStepSummary<M: FlowHost> {
    package enum Then {
        case request(any FlowValue, deadline: Duration?, timer: FlowTimerChange)
        case keep(timer: FlowTimerChange)
        case idle(timer: FlowTimerChange)
        case wait(M.BarrierKey, timeout: Duration?)
        case open(any FlowValue)
        case exit(FlowStepEnd)
        case exitAbandoning(FlowStepEnd, ask: any FlowValue)
    }
    package let then: Then
    /// The value the round answered its caller with, if it answered.
    package let answer: (any FlowValue)?
    package let owes: [M.Owed]
    /// The core keys the round ends in its commit's step (#1679).
    package let endingKeys: [M.Key]
}

extension FlowStepNext {
    package consuming func summary() -> FlowStepSummary<M> {
        let answer = self.answer.take()?.value
        let owes = self.owes
        let endingKeys = self.endingKeys
        let then: FlowStepSummary<M>.Then = switch consume self.then {
        case .request(let ask, _, let deadline, let timer): .request(ask, deadline: deadline, timer: timer)
        case .keep(let timer): .keep(timer: timer)
        case .idle(let timer): .idle(timer: timer)
        case .wait(let key, let timeout): .wait(key, timeout: timeout)
        case .open(let value): .open(value)
        case .exit(let end): .exit(end)
        case .exitAbandoning(let end, let ask, _, _): .exitAbandoning(end, ask: ask)
        }
        return FlowStepSummary(then: then, answer: answer, owes: owes, endingKeys: endingKeys)
    }
}

/// A step link's erased body.
package typealias FlowStepBody<M: FlowHost> = @Sendable (
    inout M, inout M.Frame, FlowStep, consuming FlowStepWake<any FlowValue, any FlowValue>, consuming FlowAnswerToken?
) -> FlowStepNext<M>

/// The engine's internal wake: copyable, the payloads kept by the entry that runs the body.
enum FlowWakeEvent {
    case first
    case released
    case result(any FlowValue)
    case failure(any Error)
    case timer
    /// #1637 PR 1b: a signal, run now or from the queue. Never a sequence's own wake.
    case signal(any FlowValue)

    var gate: FlowGateWake {
        switch self {
        case .first: .first
        case .released: .released
        case .result(let value): .result(value)
        case .timer: .timer
        case .failure: preconditionFailure("#954 flow engine: a failure wake reached a gate")
        case .signal: preconditionFailure("#1637 flow engine: a signal reached a gate (a signal is queued there)")
        }
    }

    /// Whether the wake is the in-flight request's own end (its result or failure).
    var endsRequest: Bool {
        switch self {
        case .result, .failure: true
        case .first, .released, .timer, .signal: false
        }
    }
}
