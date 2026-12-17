// P8 (#1637 1b): a mirror of the builder with a sixth policy parameter `Signals`, as its own
// module. Shared builders sit in an unconstrained extension; only `step` splits.
// The real bounds (Codex C2): `FlowValue: PlainData, Sendable`, and `Never` is PlainData only.
package protocol PlainData {}
extension Never: PlainData {}
package protocol FlowValue: PlainData, Sendable {}
extension Int: FlowValue {}
extension String: FlowValue {}

package protocol FlowWaitPolicy { associatedtype Key }
package enum FlowCallerWaits: FlowWaitPolicy { package typealias Key = String }
package enum FlowNoWaits: FlowWaitPolicy { package typealias Key = Never }

package protocol FlowSignalPolicy { associatedtype Signal: Sendable }
package enum FlowNoSignals: FlowSignalPolicy { package typealias Signal = Never }
package protocol FlowTakesSignals: FlowSignalPolicy where Signal: FlowValue {}
package enum FlowSignals<S: FlowValue>: FlowTakesSignals { package typealias Signal = S }

package struct Model: Sendable { package var n = 0; package init() {} }
package struct Reply: ~Copyable, Sendable { let v: Int }
package struct Token: ~Copyable, Sendable {
    init() {}
    package consuming func reply(_ v: Int) -> Reply { Reply(v: v) }
}
package enum Wake<R: Sendable, Signal: Sendable>: ~Copyable { case first, result(R), signal(Signal) }

package struct StepTo<Next: FlowValue, Waits: FlowWaitPolicy>: ~Copyable {
    var tag: String
    var answer: Reply?
    package static func keep(answer: consuming Reply? = nil) -> Self { Self(tag: "keep", answer: answer) }
    package static func open(_ v: Next, answer: consuming Reply? = nil) -> Self { Self(tag: "open", answer: answer) }
}
extension StepTo where Waits == FlowCallerWaits {
    /// Only before the commit link: `onSignal` returns `StepTo<_, FlowNoWaits>`, which has no `wait`.
    package static func wait(_ key: Waits.Key) -> Self { Self(tag: "wait \(key)", answer: nil) }
}

package struct Flow<Call: FlowValue, Carried: FlowValue, Waits: FlowWaitPolicy, Signals: FlowSignalPolicy>: Sendable {
    package var links: [String]
    package typealias Then<N: FlowValue> = Flow<Call, N, Waits, Signals>
}

package func flow<C: FlowValue>(_ name: String, call: C.Type) -> Flow<C, C, FlowCallerWaits, FlowNoSignals> { Flow(links: [name]) }
package func signalFlow<C: FlowValue, S: FlowValue>(
    _ name: String, call: C.Type, signal: S.Type, group: (@Sendable (C) -> String)? = nil, bound: Int = 8, mustArrive: Bool = false
) -> Flow<C, C, FlowCallerWaits, FlowSignals<S>> { Flow(links: [name]) }

// Shared by both entries.
extension Flow {
    package func validate<N: FlowValue>(_ label: String, yields: N.Type, _ body: @escaping @Sendable (Model, Carried) -> N) -> Then<N> {
        Then<N>(links: links + [label])
    }
    package func onFailure(_ body: @escaping @Sendable (inout Model) -> Void) -> Self { self }
}
extension Flow where Waits == FlowCallerWaits {
    package func commit<N: FlowValue>(_ label: String, yields: N.Type, _ body: @escaping @Sendable (inout Model, Carried) -> N)
        -> Flow<Call, N, FlowNoWaits, Signals> { .init(links: links + [label]) }
}

// The only split.
extension Flow where Signals == FlowNoSignals {
    package func step<N: FlowValue>(
        _ label: String, yields: N.Type,
        _ body: @escaping @Sendable (inout Model, consuming Wake<Int, Never>, consuming Token?) -> StepTo<N, Waits>
    ) -> Then<N> { Then<N>(links: links + [label]) }
}
extension Flow where Signals: FlowTakesSignals {
    /// Both bodies return `StepTo<_, FlowNoWaits>`: no step of a signal flow parks its caller, so
    /// no signal ever meets a parked step (Codex C3/C4).
    package func step<N: FlowValue>(
        _ label: String, yields: N.Type,
        _ body: @escaping @Sendable (inout Model, consuming Wake<Int, Never>, consuming Token?) -> StepTo<N, FlowNoWaits>,
        onSignal: @escaping @Sendable (inout Model, Signals.Signal, consuming Token?) -> StepTo<N, FlowNoWaits>
    ) -> Then<N> { Then<N>(links: links + [label]) }
}

// The ending carries the policy too (Review's G1: today's `FlowEnding` has no `Signals`), so a
// signal flow's `end()` returns its signal type and a plain flow's stays `TypedFlow`.
package struct Ending<Call: FlowValue, Signals: FlowSignalPolicy>: Sendable { package var links: [String] }
package struct TypedFlow<Call: FlowValue>: Sendable { package var links: [String] }
package struct TypedSignalFlow<Call: FlowValue, Signal: FlowValue>: Sendable { package var links: [String] }
extension Flow {
    package func onDrain(_ exit: @escaping @Sendable (Model) -> Void) -> Ending<Call, Signals> { .init(links: links + ["onDrain"]) }
}
extension Ending {
    /// A modifier typed on `Call`, as `FlowEnding.generation` is today.
    package func generation(_ source: @escaping @Sendable (Call) -> UInt64?) -> Self { self }
}
extension Ending where Signals == FlowNoSignals {
    package func end() -> TypedFlow<Call> { .init(links: links) }
}
extension Ending where Signals: FlowTakesSignals {
    package func end() -> TypedSignalFlow<Call, Signals.Signal> { .init(links: links) }
}

// The set and the starts (Codex C1): `add` keeps the signal type into a start, and the host's
// typed signal entry takes only that type.
package struct FlowStart<Call: FlowValue>: Sendable { package let index: Int }
package struct FlowSignalStart<Call: FlowValue, Signal: FlowValue>: Sendable {
    package let start: FlowStart<Call>
}
package struct FlowSet: Sendable {
    package private(set) var count = 0
    package init() {}
    package mutating func add<C>(_ flow: TypedFlow<C>) -> FlowStart<C> { count += 1; return .init(index: count - 1) }
    package mutating func add<C, S>(_ flow: TypedSignalFlow<C, S>) -> FlowSignalStart<C, S> {
        count += 1; return .init(start: .init(index: count - 1))
    }
}
package struct Host {
    package init() {}
    package func begin<C>(_ start: FlowStart<C>, value: C) -> Int { start.index }
    package func signal<C, S>(_ start: FlowSignalStart<C, S>, instance: Int, _ signal: S) -> Bool { true }
    package func signal<C, S>(_ start: FlowSignalStart<C, S>, group: String, _ signal: S) -> [Int] { [] }
}
