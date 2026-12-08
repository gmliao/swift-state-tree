// #954 P11 (plan 2026-12-05-chain-api.md, rev 0.3.7): a gate's body is told why it runs, and a
// gate's request resolves to a type the gate declares (`resolving:`), as `.prepare` declares it.
// The carried value stays the previous link's across every run; the result arrives as the wake.
// Stand-ins for the engine's types, in P9's style: the probe checks the spelling's typing.
// Run: swiftc -typecheck -swift-version 6 <this file>
// Negative cases, one -D each:
//   REQUEST_WITHOUT_RESOLVING: `.request` in a gate that declares no `resolving:`;
//   RESULT_OF_ANOTHER_TYPE: the body reads the result as another type than `resolving:` names;
//   WAIT_WITHOUT_CALLER: `.wait` in a flow with no caller (its key is `Never`);
//   RESULT_REPLACES_VALUE: opening with the result where the gate yields the carried type.

protocol FlowValue: Sendable {}
extension Int: FlowValue {}
extension String: FlowValue {}
struct Ticket: FlowValue { var raw: Int }
struct Effect: Sendable { var name: String }
struct Model {}

enum FlowWake<Resolved: Sendable>: Sendable {
    case first
    case released(cancelled: Bool)
    case result(Resolved)
    case timer
}

protocol WaitPolicy { associatedtype Key }
enum CallerWaits: WaitPolicy { typealias Key = String }
enum NoCallerWaits: WaitPolicy { typealias Key = Never }

struct FlowGate<Resolved: Sendable, Next: FlowValue, Waits: WaitPolicy> {
    static func open(_ value: Next) -> Self { .init() }
    static func wait(_ key: Waits.Key, timeout: Duration? = nil) -> Self { .init() }
    static func after(_ delay: Duration) -> Self { .init() }
}
extension FlowGate where Resolved: FlowValue {
    static func request(_ effect: Effect, deadline: Duration? = nil) -> Self { .init() }
}

struct Gated<Value: FlowValue>: FlowValue { var value: Value; var waited: Bool }

struct Flow<Carried: FlowValue, Waits: WaitPolicy> {
    /// A gate that files no request.
    func gate<Next: FlowValue>(
        yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (Model, Carried, FlowWake<Never>) -> FlowGate<Never, Next, Waits>
    ) -> Flow<Gated<Next>, Waits> { .init() }

    /// A gate whose requests resolve to `Resolved`.
    func gate<Resolved: FlowValue, Next: FlowValue>(
        resolving: Resolved.Type, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping @Sendable (Model, Carried, FlowWake<Resolved>) -> FlowGate<Resolved, Next, Waits>
    ) -> Flow<Gated<Next>, Waits> { .init() }
}

// The positive cases.

/// A gate that waits once, with a caller.
let waits = Flow<Int, CallerWaits>().gate(yields: Int.self, maxRuns: 2) { _, value, wake in
    if case .first = wake { return .wait("leave") }
    return .open(value)
}

/// A gate that asks for a ticket, then opens with the carried value and the ticket's number: the
/// request's type (`Ticket`) is not the carried type (`Int`), and neither replaces the other.
let requests = Flow<Int, NoCallerWaits>().gate(resolving: Ticket.self, yields: String.self) { _, value, wake in
    switch wake {
    case .first: return .request(Effect(name: "ticket"))
    case .result(let ticket): return .open("\(value) under \(ticket.raw)")
    case .released, .timer: return .after(.seconds(1))
    }
}

/// A gate that polls: deferred, never a loop in one step.
let polls = Flow<Int, NoCallerWaits>().gate(yields: Int.self) { _, value, wake in
    if case .timer = wake { return .open(value) }
    return .after(.milliseconds(100))
}

#if REQUEST_WITHOUT_RESOLVING
let bad1 = Flow<Int, NoCallerWaits>().gate(yields: Int.self) { _, value, wake in
    if case .first = wake { return .request(Effect(name: "ticket")) }
    return .open(value)
}
#endif

#if RESULT_OF_ANOTHER_TYPE
let bad2 = Flow<Int, NoCallerWaits>().gate(resolving: Ticket.self, yields: Int.self) { _, value, wake in
    if case .result(let ticket) = wake { return .open(value + ticket) }
    return .request(Effect(name: "ticket"))
}
#endif

#if WAIT_WITHOUT_CALLER
let bad3 = Flow<Int, NoCallerWaits>().gate(yields: Int.self) { _, value, wake in
    if case .first = wake { return .wait("leave") }
    return .open(value)
}
#endif

#if RESULT_REPLACES_VALUE
let bad4 = Flow<Int, NoCallerWaits>().gate(resolving: Ticket.self, yields: Int.self) { _, value, wake in
    if case .result(let ticket) = wake { return .open(ticket) }
    return .request(Effect(name: "ticket"))
}
#endif
