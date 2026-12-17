// #1637 PR 1b (plan `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md` §3.2.1): whether a
// flow takes signals, as a policy parameter of the builder, the way `Waits` says whether a link
// may park the caller. `flow(...)` builds a `FlowNoSignals` flow and `signalFlow(...)` a
// `FlowSignals<S>` one; every builder but `step` is shared, and `step` splits on the policy.

/// A flow's signal policy: the type its signals have (`Never` for a flow that takes none).
package protocol FlowSignalPolicy {
    /// `Sendable` here, `FlowValue` on `FlowTakesSignals`: `Never` is `PlainData` but not a
    /// `FlowValue`, and making it one would expose the `Ask: FlowValue` overloads to a step that
    /// files no request.
    associatedtype Signal: Sendable
}

/// A flow that takes no signals: `flow(...)`.
package enum FlowNoSignals: FlowSignalPolicy {
    package typealias Signal = Never
}

/// A flow that takes signals: its steps have an `onSignal` body.
package protocol FlowTakesSignals: FlowSignalPolicy where Signal: FlowValue {}

/// The policy of a flow whose signals are `S`: `signalFlow(_:call:signal:)`.
package enum FlowSignals<S: FlowValue>: FlowTakesSignals {
    package typealias Signal = S
}
