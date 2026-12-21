// The typed step link (#1637 §3.1): `Flow.step(_:resolves:yields:…)`. The wake and the answer
// token are the body's own `consuming` parameters.
//
//     .step("retry", resolves: LoadResult.self, yields: Done.self, run: { ask, worker in … }) { model, frame, step, wake, answer in
//         switch consume wake {
//         case .first:
//             return .request(LoadAsk(id: model.id), deadline: .seconds(5))
//         case .result(let result, _):
//             model.apply(result)
//             if result.done, let token = consume answer { return .exit(.done(result.value), answer: token.reply(result.value)) }
//             return .request(LoadAsk(id: model.id))
//         case .timer: return .keep(timer: .rearm(step.now + .seconds(1)))
//         case .released: return .open(Done())
//         default: return .exit(.failed(LoadError.failed))
//         }
//     }

/// What a typed step round returns: the erased `FlowStepNext`, built only from the link's own
/// types (its requests' `Ask`, the value it opens with, the host's wait key).
package struct FlowStepTo<M: FlowHost, Ask: Sendable, Next: FlowValue, Waits: FlowWaitPolicy>: ~Copyable {
    var erased: FlowStepNext<M>
    init(_ erased: consuming FlowStepNext<M>) { self.erased = erased }

    /// Leaves the request in flight (not on its own result's wake: `.idle` is the spelling there).
    package static func keep(timer: FlowTimerChange = .keep, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.keep(timer: timer, answer: answer, owes: owes))
    }
    /// No request out (one in flight is retired): waits for the timer, or the instance's end.
    package static func idle(timer: FlowTimerChange = .keep, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.idle(timer: timer, answer: answer, owes: owes))
    }
    /// On to the next link with `value`.
    package static func open(_ value: Next, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.open(value, answer: answer, owes: owes))
    }
    /// The instance ends: `.done(v)` answers a still-unanswered caller with `v`.
    package static func exit(_ end: FlowStepEnd, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.exit(end, answer: answer, owes: owes))
    }

    /// #1679: the core keys this round ends in its commit's step, after the final check (the
    /// commit link's rounds only; a key the engine owns is refused). `.idle(answer: …).ending([k])`.
    package consuming func ending(_ keys: [M.Key]) -> Self {
        erased.endingKeys = keys
        return self
    }
}

extension FlowStepTo where Waits == FlowCallerWaits<M> {
    /// Parks the caller on `key` until its release (`.released`) or `timeout` (`onFailure`). It
    /// takes no answer: the caller it parks is the one an answer would release. Only before the
    /// commit link: a post-commit step and a signal flow's `onSignal` (P9) can't spell it.
    package static func wait(_ key: M.BarrierKey, timeout: Duration? = nil, owes: [M.Owed] = []) -> Self {
        Self(.wait(key, timeout: timeout, owes: owes))
    }
}

extension FlowStepTo where Ask: FlowValue {
    /// Files a request: the link's `run` takes `ask` in the worker; its result wakes the body
    /// (`.result`). A request still in flight is retired first.
    package static func request(_ ask: Ask, payload: consuming FlowOpaquePayload = .empty, deadline: Duration? = nil,
                                timer: FlowTimerChange = .keep, answer: consuming FlowReply? = nil, owes: [M.Owed] = []) -> Self {
        Self(.request(ask, payload: payload, deadline: deadline, timer: timer, answer: answer, owes: owes))
    }
    /// The instance ends and `ask` is filed and ended in this step: its worker launches
    /// cancelled. No answer token: the engine answers a still-unanswered caller.
    package static func exit(_ end: FlowStepEnd, abandoning ask: Ask, payload: consuming FlowOpaquePayload = .empty,
                             deadline: Duration? = nil, owes: [M.Owed] = []) -> Self {
        Self(.exit(end, abandoning: ask, payload: payload, deadline: deadline, owes: owes))
    }
}

extension Flow where Signals == FlowNoSignals {
    /// A step link (#1637 §3.1): its body runs once per wake, with the model `inout` and no
    /// carried value, until it opens (`yields`) or exits. Its wake and its answer token come as
    /// their own `consuming` parameters. `run` resolves its requests in the worker. `maxRuns`:
    /// nil, unbounded. `failures`: a failed request wakes the body with `.failure` instead of
    /// taking `onFailure` (a deadline still takes `onFailure`).
    package func step<Ask: FlowValue, Resolved: FlowValue, Next: FlowValue>(
        _ label: String, resolves: Resolved.Type, yields: Next.Type, maxRuns: Int? = nil, failures: Bool = false,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ body: @escaping @Sendable (inout M, inout M.Frame, FlowStep, consuming FlowStepWake<Resolved, Never>, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Ask, Next, Waits>
    ) -> Then<Next> {
        let mismatch = parts.mismatch(label, Resolved.self)
        let link = FlowLink<M>.step(label, maxRuns: maxRuns, resolves: FlowTypeCheck(Resolved.self), failures: failures,
                                    run: eraseRun(label, run)) { model, frame, step, wake, answer in
            body(&model, &frame, step, Self.typedWake(wake, mismatch: mismatch), answer).erased
        }
        return .init(parts: parts.adding(label, link, commits: false))
    }

    /// A step link that files no request: its wakes are its timer, its wait's release and its
    /// signals (PR 1b).
    package func step<Next: FlowValue>(
        _ label: String, yields: Next.Type, maxRuns: Int? = nil,
        _ body: @escaping @Sendable (inout M, inout M.Frame, FlowStep, consuming FlowStepWake<Never, Never>, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Never, Next, Waits>
    ) -> Then<Next> {
        let link = FlowLink<M>.step(label, maxRuns: maxRuns, resolves: FlowTypeCheck(Never.self), failures: false, run: nil) { model, frame, step, wake, answer in
            body(&model, &frame, step, Self.typedWake(wake, resolving: { _ in preconditionFailure("a step that declares no `resolves:` files no request") }), answer).erased
        }
        return .init(parts: parts.adding(label, link, commits: false))
    }

}

extension Flow {
    /// The erased wake, typed, in a named function (#1637 P5: a closure with inferred parameters
    /// that partially consumes a noncopyable value hits a 6.4 compiler bug).
    static func typedWake<Resolved: Sendable>(
        _ wake: consuming FlowStepWake<any FlowValue, any FlowValue>, resolving resolved: (any FlowValue) -> Resolved
    ) -> FlowStepWake<Resolved, Never> {
        switch consume wake {
        case .first(let payload): .first(payload: payload)
        case .result(let value, let payload): .result(resolved(value), payload: payload)
        case .failure(let error): .failure(error)
        case .timer: .timer
        case .released: .released
        // The signal entries refuse a signal to a plain definition, and a signal flow's wrapper
        // routes its signals to `onSignal` before this: an engine invariant, as `flowCast`'s.
        case .signal: preconditionFailure("#1637 flow engine: a plain definition's step got a signal: the entry refuses it")
        }
    }

    static func typedWake<Resolved: FlowValue>(
        _ wake: consuming FlowStepWake<any FlowValue, any FlowValue>, mismatch: @escaping @Sendable (any FlowValue) -> String
    ) -> FlowStepWake<Resolved, Never> {
        typedWake(wake, resolving: { flowCast($0, mismatch) })
    }
}

extension Flow where Signals: FlowTakesSignals {
    /// A step link of a signal flow (#1637 PR 1b, plan §3.2.1): `body` runs on the link's own
    /// wakes and `onSignal` on each signal, with the signal as a plain value and the answer
    /// token, since any run of a step may answer its caller. `onSignal` is required: a step that
    /// ignores signals returns `.keep()`. Neither body can park the caller (`FlowNoWaits`, plan
    /// §3.2.2): no signal meets a parked step. Otherwise as the plain flow's `step`.
    package func step<Ask: FlowValue, Resolved: FlowValue, Next: FlowValue>(
        _ label: String, resolves: Resolved.Type, yields: Next.Type, maxRuns: Int? = nil, failures: Bool = false,
        run: @escaping @Sendable (Ask, FlowWorker<M>) async throws -> Resolved,
        _ body: @escaping @Sendable (inout M, inout M.Frame, FlowStep, consuming FlowStepWake<Resolved, Never>, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Ask, Next, FlowNoWaits>,
        onSignal: @escaping @Sendable (inout M, inout M.Frame, FlowStep, Signals.Signal, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Ask, Next, FlowNoWaits>
    ) -> Then<Next> {
        let mismatch = parts.mismatch(label, Resolved.self)
        let signalMismatch = parts.mismatch(label, Signals.Signal.self)
        let link = FlowLink<M>.step(label, maxRuns: maxRuns, resolves: FlowTypeCheck(Resolved.self), failures: failures,
                                    run: eraseRun(label, run)) { model, frame, step, wake, answer in
            Self.routed(&model, &frame, step, wake, answer, signalMismatch: signalMismatch, onSignal: onSignal) { model, frame, step, wake, answer in
                body(&model, &frame, step, Self.typedWake(wake, mismatch: mismatch), answer)
            }.erased
        }
        return .init(parts: parts.adding(label, link, commits: false))
    }

    /// A step link of a signal flow that files no request: its wakes are its timer and its
    /// signals.
    package func step<Next: FlowValue>(
        _ label: String, yields: Next.Type, maxRuns: Int? = nil,
        _ body: @escaping @Sendable (inout M, inout M.Frame, FlowStep, consuming FlowStepWake<Never, Never>, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Never, Next, FlowNoWaits>,
        onSignal: @escaping @Sendable (inout M, inout M.Frame, FlowStep, Signals.Signal, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Never, Next, FlowNoWaits>
    ) -> Then<Next> {
        let signalMismatch = parts.mismatch(label, Signals.Signal.self)
        let link = FlowLink<M>.step(label, maxRuns: maxRuns, resolves: FlowTypeCheck(Never.self), failures: false, run: nil) { model, frame, step, wake, answer in
            Self.routed(&model, &frame, step, wake, answer, signalMismatch: signalMismatch, onSignal: onSignal) { model, frame, step, wake, answer in
                body(&model, &frame, step, Self.typedWake(wake, resolving: { _ in preconditionFailure("a step that declares no `resolves:` files no request") }), answer)
            }.erased
        }
        return .init(parts: parts.adding(label, link, commits: false))
    }

    /// Routes a signal to `onSignal` and every other wake to `body`, in a named function (P5),
    /// with statements, not a `switch` expression, over the noncopyable wake (#1660).
    static func routed<Ask, Next>(
        _ model: inout M, _ frame: inout M.Frame, _ step: FlowStep,
        _ wake: consuming FlowStepWake<any FlowValue, any FlowValue>, _ answer: consuming FlowAnswerToken?,
        signalMismatch: @escaping @Sendable (any FlowValue) -> String,
        onSignal: (inout M, inout M.Frame, FlowStep, Signals.Signal, consuming FlowAnswerToken?) -> FlowStepTo<M, Ask, Next, FlowNoWaits>,
        body: (inout M, inout M.Frame, FlowStep, consuming FlowStepWake<any FlowValue, any FlowValue>, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Ask, Next, FlowNoWaits>
    ) -> FlowStepTo<M, Ask, Next, FlowNoWaits> {
        guard wake.kind == .signal else { return body(&model, &frame, step, wake, answer) }
        switch consume wake {
        case .signal(let value):
            return onSignal(&model, &frame, step, flowCast(value, signalMismatch), answer)
        default:
            preconditionFailure("#1637 flow engine: a wake of kind signal that isn't a signal")
        }
    }
}
