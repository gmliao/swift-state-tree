// #954 P2 (chain-inferred): type-check time and diagnostics of a 16-link flow with distinct seam types.
// Generated; run: swiftc -typecheck -swift-version 6 <file>. Results in the plan's Probes section.
struct Model { var n = 0 }
struct Turn {}
enum Effect: Sendable { case e(Int) }
struct T0: Sendable { var v = 0 }
struct T1: Sendable { var v = 1 }
struct T2: Sendable { var v = 2 }
struct T3: Sendable { var v = 3 }
struct T4: Sendable { var v = 4 }
struct T5: Sendable { var v = 5 }
struct T6: Sendable { var v = 6 }
struct T7: Sendable { var v = 7 }
struct T8: Sendable { var v = 8 }
struct T9: Sendable { var v = 9 }
struct T10: Sendable { var v = 10 }
struct T11: Sendable { var v = 11 }
struct T12: Sendable { var v = 12 }
struct T13: Sendable { var v = 13 }
struct T14: Sendable { var v = 14 }
struct T15: Sendable { var v = 15 }
struct T16: Sendable { var v = 16 }
struct Chain<In: Sendable, Out: Sendable> {
    func request<R: Sendable>(_ name: StaticString, _ body: @escaping (inout Model, Out, inout Turn) -> Effect) -> Chain<In, R> { .init() }
    func then<R: Sendable>(_ name: StaticString, _ body: @escaping (inout Model, Out, inout Turn) throws -> R) -> Chain<In, R> { .init() }
}
func start<In: Sendable>(_ t: In.Type) -> Chain<In, In> { .init() }
let flow = start(T0.self)
    .request("l0") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l1") { m, v, t in m.n += v.v; return T2() }
    .request("l2") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l3") { m, v, t in m.n += v.v; return T4() }
    .request("l4") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l5") { m, v, t in m.n += v.v; return T6() }
    .request("l6") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l7") { m, v, t in m.n += v.v; return T8() }
    .request("l8") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l9") { m, v, t in m.n += v.v; return T10() }
    .request("l10") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l11") { m, v, t in m.n += v.v; return T12() }
    .request("l12") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l13") { m, v, t in m.n += v.v; return T14() }
    .request("l14") { (m: inout Model, v, t: inout Turn) -> Effect in m.n += v.v; return .e(v.v) }
    .then("l15") { m, v, t in m.n += v.v; return T16() }
