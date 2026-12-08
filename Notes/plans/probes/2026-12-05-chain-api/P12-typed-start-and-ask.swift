// #954 P12 (plan 2026-12-05-chain-api.md, rev 0.3.8, D42): a typed flow keeps its types up to the
// host boundary. Its start takes the flow's call type, and a caller exactly when the flow has
// one; a typed link files only an ask of the type it resolves.
// Stand-ins for the engine's types, in P9's style: the probe checks the spelling's typing.
// Run: swiftc -typecheck -swift-version 6 <this file>
// Negative cases, one -D each:
//   BEGIN_WITH_ANOTHER_TYPE: a start begun with a value that isn't the flow's call type;
//   CALLER_FLOW_WITHOUT_CALLER: a caller's flow begun with no caller;
//   TRIGGER_FLOW_WITH_CALLER: a trigger's flow begun with a caller;
//   ASK_OF_ANOTHER_TYPE: a `.prepare` link that resolves `Outputs` files an ask of `Ticket`;
//   GATE_ASK_OF_ANOTHER_TYPE: a gate that resolves `Ticket` files an ask of `Outputs`.

protocol FlowValue: Sendable {}
extension Int: FlowValue {}
extension String: FlowValue {}
struct Ticket: FlowValue { var raw: Int }
struct Outputs: FlowValue { var count: Int }
struct Request: Sendable { var name: String }
struct Model {}
struct InputID {}

enum FlowCaller {}
enum FlowTrigger {}

/// The host's request with the type its result resolves to.
struct FlowAsk<Resolved: FlowValue>: Sendable {
    let request: Request
    init(_ request: Request, resolving: Resolved.Type) { self.request = request }
}

// The host states each pairing once, where it declares the request.
extension FlowAsk where Resolved == Outputs {
    static func resolveJoin() -> Self { .init(Request(name: "join"), resolving: Outputs.self) }
}
extension FlowAsk where Resolved == Ticket {
    static func ticket() -> Self { .init(Request(name: "ticket"), resolving: Ticket.self) }
}

enum FlowWake<Resolved: Sendable>: Sendable {
    case first
    case released
    case result(Resolved)
    case timer
}

struct FlowGate<Resolved: Sendable, Next: FlowValue> {
    static func open(_ value: Next) -> Self { .init() }
}
extension FlowGate where Resolved: FlowValue {
    static func request(_ ask: FlowAsk<Resolved>, deadline: Duration? = nil) -> Self { .init() }
}

struct TypedFlow<Origin, Call: FlowValue> {}
struct FlowStart<Origin, Call: FlowValue> { let index: Int }

struct FlowSet {
    var count = 0
    mutating func add<Origin, Call>(_ flow: TypedFlow<Origin, Call>) -> FlowStart<Origin, Call> {
        count += 1
        return FlowStart(index: count - 1)
    }
}

struct Flow<Origin, Call: FlowValue, Carried: FlowValue> {
    func prepare<Resolved: FlowValue, Next: FlowValue>(
        resolving: Resolved.Type, yields: Next.Type,
        _ prepare: @escaping @Sendable (Model, Carried) -> FlowAsk<Resolved>,
        apply: @escaping @Sendable (inout Model, Resolved) -> Next
    ) -> Flow<Origin, Call, Next> { .init() }

    func gate<Resolved: FlowValue, Next: FlowValue>(
        resolving: Resolved.Type, yields: Next.Type,
        _ body: @escaping @Sendable (Model, Carried, FlowWake<Resolved>) -> FlowGate<Resolved, Next>
    ) -> Flow<Origin, Call, Next> { .init() }

    func end() -> TypedFlow<Origin, Call> { .init() }
}
extension Flow where Origin == FlowCaller, Call == Carried {
    init(call: Call.Type) {}
}
extension Flow where Origin == FlowTrigger, Call == Carried {
    init(trigger: Call.Type) {}
}

struct Host {
    mutating func flowBegin<Call>(_ start: FlowStart<FlowCaller, Call>, caller: InputID, value: Call) {}
    mutating func flowBegin<Call>(_ start: FlowStart<FlowTrigger, Call>, value: Call) {}
}

// The positive cases.

var set = FlowSet()

/// A caller's flow that begins with a `String` and resolves the join's outputs.
let join = set.add(
    Flow(call: String.self)
        .prepare(resolving: Outputs.self, yields: Int.self) { _, _ in .resolveJoin() } apply: { _, outputs in outputs.count }
        .end())

/// A trigger's flow that begins with an `Int`; its gate asks for a ticket.
let sweep = set.add(
    Flow(trigger: Int.self)
        .gate(resolving: Ticket.self, yields: Int.self) { _, value, wake in
            if case .result(let ticket) = wake { return .open(value + ticket.raw) }
            return .request(.ticket())
        }
        .end())

var host = Host()
host.flowBegin(join, caller: InputID(), value: "alice")
host.flowBegin(sweep, value: 3)

#if BEGIN_WITH_ANOTHER_TYPE
host.flowBegin(join, caller: InputID(), value: 7)
#endif

#if CALLER_FLOW_WITHOUT_CALLER
host.flowBegin(join, value: "alice")
#endif

#if TRIGGER_FLOW_WITH_CALLER
host.flowBegin(sweep, caller: InputID(), value: 3)
#endif

#if ASK_OF_ANOTHER_TYPE
let bad4 = Flow(call: String.self)
    .prepare(resolving: Outputs.self, yields: Int.self) { _, _ in .ticket() } apply: { _, outputs in outputs.count }
#endif

#if GATE_ASK_OF_ANOTHER_TYPE
let bad5 = Flow(trigger: Int.self)
    .gate(resolving: Ticket.self, yields: Int.self) { _, value, wake in
        if case .result(let ticket) = wake { return .open(value + ticket.raw) }
        return .request(.resolveJoin())
    }
#endif
