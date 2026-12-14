// Question (P2, #1533): what can't be written? Each CASEn is compiled with
// `swiftc -swift-version 6 -emit-sil -o /dev/null -D CASEn` (`-emit-sil`, not `-typecheck`:
// region isolation runs only when SIL is made). CASE0 is the control (compiles). CASE1 to CASE9
// must not compile. Not rerun by CI (expected failures); the diagnostics are in the `.out`.
//
// ---- prelude: a toy execution domain, declaration only (the same text in P1, P2, P8, P11 and P17) ----
// An actor `DomainHost` owns the serial executor and nothing else: no stepping set, no refusal, no
// journal. Members borrow its executor. `tell` and `ask` are typed labels on a synchronous call:
// the wrapper runs the body exactly as `assumeIsolated` would, in the same order, and carries
// nothing beyond the label. The body is a non-async closure, so it cannot contain an `await`.

actor DomainHost {}

protocol DomainMember: Actor {
    nonisolated var domain: DomainHost { get }
}

/// A typed operation: the request IS the operation. `id` names it (not a type name); the callee is
/// the logical target; the fields are plain data and compare structurally.
protocol DomainOp: Sendable, Equatable {
    associatedtype Callee: DomainMember
    associatedtype Answer: Sendable
    static var id: String { get }
    func perform(on callee: isolated Callee) -> Answer
}

/// A checked handle on a member of the caller's own domain. Not `Sendable`; every call takes the
/// caller as an `isolated` parameter, so only code on a member's executor can make one.
struct Near<B: DomainMember> {
    fileprivate let target: B
    /// A callee of another domain is fatal at the call site, as today's `assumeIsolated` trap is:
    /// a thrown error could be swallowed and silently drop an in-step call.
    init(_ target: B, from caller: isolated some DomainMember) {
        precondition(target.domain === caller.domain, "Near: \(B.self) is in another domain than its caller \(type(of: caller))")
        self.target = target
    }

    /// A same-domain synchronous access, declared: the checked, typed form of `assumeIsolated`
    /// (for the sites that are not a call out of the machine's step).
    func run<R: Sendable>(from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> R) -> R {
        let target = self.target
        return target.assumeIsolated { body($0) }
    }
    /// A call out of the machine's step that hands something out; no answer.
    func tell<Op: DomainOp>(_ op: Op, from caller: isolated some DomainMember) where Op.Callee == B, Op.Answer == Void {
        run(from: caller) { op.perform(on: $0) }
    }
    /// A call out of the machine's step with an answer the step uses; the callee may change.
    func ask<Op: DomainOp>(_ op: Op, from caller: isolated some DomainMember) -> Op.Answer where Op.Callee == B {
        run(from: caller) { op.perform(on: $0) }
    }
}
@available(*, unavailable) extension Near: Sendable {}

/// The same declaration for machine code (synchronous, value-type, no isolation of its own): a
/// `Sendable` value with a name and a callee, checked at construction. The executor is checked at
/// run time by the `assumeIsolated` it makes, exactly as today.
struct Port<B: DomainMember>: Sendable {
    let name: String
    private let callee: B
    init(domain: DomainHost, name: String, callee: B) {
        precondition(callee.domain === domain, "Port \(name): callee \(B.self) is in another domain")
        self.name = name; self.callee = callee
    }
    func tell<Op: DomainOp>(_ op: Op) where Op.Callee == B, Op.Answer == Void {
        let callee = self.callee
        callee.assumeIsolated { op.perform(on: $0) }
    }
    func ask<Op: DomainOp>(_ op: Op) -> Op.Answer where Op.Callee == B {
        let callee = self.callee
        return callee.assumeIsolated { op.perform(on: $0) }
    }
}
// ---- end of prelude ----
actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var phase = 0
    func advance() -> Int { phase += 1; return phase }
    init(domain: DomainHost) { self.domain = domain }
}
actor Other: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    init(domain: DomainHost) { self.domain = domain }
}
struct Phase: DomainOp {
    typealias Callee = Keeper
    static let id = "phase"
    func perform(on callee: isolated Keeper) -> Int { callee.advance() }
}
struct Returning: DomainOp {            // for CASE6: an answer, used with `tell`
    typealias Callee = Keeper
    static let id = "returning"
    func perform(on callee: isolated Keeper) -> Int { 1 }
}

actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var kept: Near<Keeper>? = nil
    init(domain: DomainHost) { self.domain = domain }

    #if CASE0
    func control(_ keeper: Keeper) -> Int {
        let near = Near(keeper, from: self)
        return near.ask(Phase(), from: self)
    }
    #endif
    #if CASE2
    // A handle sent into a task.
    func leak(_ keeper: Keeper) throws {
        let near = Near(keeper, from: self)
        Task.detached { _ = near.ask(Phase(), from: self) }
    }
    #endif
    #if CASE2b
    // The same, with an `await`: still refused (a non-`Sendable` handle can't be sent).
    func leak(_ keeper: Keeper) throws {
        let near = Near(keeper, from: self)
        Task.detached { _ = await near.ask(Phase(), from: self) }
    }
    #endif
    #if CASE2c
    // Sent and then reused in the sending isolation.
    func leakAndReuse(_ keeper: Keeper) throws -> Int {
        let near = Near(keeper, from: self)
        Task.detached { _ = near }
        return near.ask(Phase(), from: self)
    }
    #endif
    #if CASE3
    // A handle kept in the member, read from nonisolated code.
    func keep(_ keeper: Keeper) throws { kept = Near(keeper, from: self) }
    nonisolated func peek() -> Bool { kept != nil }
    #endif
    #if CASE4
    // No `await` in a body: the body is a non-async closure.
    func awaiting(_ keeper: Keeper) throws -> Int {
        let near = Near(keeper, from: self)
        return near.run(from: self) { _ in await Task.yield(); return 1 }
    }
    #endif
    #if CASE5
    // An operation for a Keeper, asked of a handle on an Other.
    func wrongCallee(_ other: Other) throws -> Int {
        let near = Near(other, from: self)
        return near.ask(Phase(), from: self)
    }
    #endif
    #if CASE6
    // `tell` with an operation that answers.
    func tellsAnAnswer(_ keeper: Keeper) throws {
        let near = Near(keeper, from: self)
        near.tell(Returning(), from: self)
    }
    #endif
}

#if CASE7
// A value-type worker (as `AdapterAccess` is) has no isolated caller to pass: its methods are
// nonisolated, so the declared call can't be written, however likely it is to run on the executor.
struct Access {
    let near: Near<Keeper>
    let adapter: Adapter
    func ticket() -> Int { near.ask(Phase(), from: adapter) }
}
#endif
#if CASE7b
// The same for a nonisolated forwarder (as `forwardSync` is).
extension Adapter {
    nonisolated func forward(_ keeper: Keeper) -> Int {
        Near(keeper, from: self).ask(Phase(), from: self)
    }
}
#endif
#if CASE8
// An operation that carries a state value that isn't Equatable (as the sync call's generic state
// isn't): the plain-data, comparable request can't be synthesized.
struct Snapshot: Sendable { let values: [Int] }
struct SyncWithState: DomainOp {
    typealias Callee = Keeper
    static let id = "sync"
    let state: Snapshot
    func perform(on callee: isolated Keeper) -> Int { state.values.count }
}
#endif
#if CASE9
// An operation that carries a keeper identity (an AnyObject, as the witness's argument is).
struct Witness: DomainOp {
    typealias Callee = Keeper
    static let id = "witness"
    let owner: AnyObject
    func perform(on callee: isolated Keeper) -> Bool { true }
}
#endif

#if CASE1
// Outside code (a nonisolated, synchronous function) makes the call itself: it can't satisfy the
// `isolated` caller parameter without an `await`.
func outside(_ adapter: Adapter, _ keeper: Keeper) throws -> Int {
    let near = Near(keeper, from: adapter)
    return near.ask(Phase(), from: adapter)
}
#endif
