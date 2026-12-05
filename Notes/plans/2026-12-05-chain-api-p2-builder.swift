// #954 P2 (builder): type-check time and diagnostics of a 16-link flow with distinct seam types.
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
struct Link<In: Sendable, Out: Sendable> { let name: StaticString }
func Request<In: Sendable, R: Sendable>(_ name: StaticString, from: In.Type, expecting: R.Type, _ body: @escaping (inout Model, In, inout Turn) -> Effect) -> Link<In, R> { .init(name: name) }
func Then<In: Sendable, R: Sendable>(_ name: StaticString, from: In.Type, yields: R.Type, _ body: @escaping (inout Model, In, inout Turn) throws -> R) -> Link<In, R> { .init(name: name) }
struct Seq<In: Sendable, Out: Sendable> {}
@resultBuilder enum FlowBuilder {
    static func buildPartialBlock<I, O>(first: Link<I, O>) -> Seq<I, O> { .init() }
    static func buildPartialBlock<I, M, O>(accumulated: Seq<I, M>, next: Link<M, O>) -> Seq<I, O> { .init() }
}
func Flow<I, O>(@FlowBuilder _ body: () -> Seq<I, O>) -> Seq<I, O> { body() }
let flow = Flow {
    Request("l0", from: T0.self, expecting: T1.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l1", from: T1.self, yields: T2.self) { m, v, t in m.n += v.v; return T2() }
    Request("l2", from: T2.self, expecting: T3.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l3", from: T3.self, yields: T4.self) { m, v, t in m.n += v.v; return T4() }
    Request("l4", from: T4.self, expecting: T5.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l5", from: T5.self, yields: T6.self) { m, v, t in m.n += v.v; return T6() }
    Request("l6", from: T6.self, expecting: T7.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l7", from: T7.self, yields: T8.self) { m, v, t in m.n += v.v; return T8() }
    Request("l8", from: T8.self, expecting: T9.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l9", from: T9.self, yields: T10.self) { m, v, t in m.n += v.v; return T10() }
    Request("l10", from: T10.self, expecting: T11.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l11", from: T11.self, yields: T12.self) { m, v, t in m.n += v.v; return T12() }
    Request("l12", from: T12.self, expecting: T13.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l13", from: T13.self, yields: T14.self) { m, v, t in m.n += v.v; return T14() }
    Request("l14", from: T14.self, expecting: T15.self) { m, v, t in m.n += v.v; return .e(v.v) }
    Then("l15", from: T15.self, yields: T16.self) { m, v, t in m.n += v.v; return T16() }
}
