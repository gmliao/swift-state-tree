// Question (P2, #1533): what can't be written? Each CASEn is compiled with
// `swiftc -swift-version 6 -emit-sil -o /dev/null -D CASEn` (`-emit-sil`, not `-typecheck`:
// region isolation runs only when SIL is made). CASE0 is the control (compiles). CASE1 to CASE6
// must not compile. Not rerun by CI (expected failures); the diagnostics are in the `.out`.
//
// ---- prelude: a toy execution domain, declaration only (identical in P1, P2, P8, P11) ----
// An actor `DomainHost` owns the serial executor and nothing else: no stepping set, no refusal, no
// journal. Members borrow its executor. `tell` and `ask` are typed labels on a synchronous call:
// the wrapper runs the body exactly as `assumeIsolated` would, in the same order, and carries
// nothing beyond the label. The body is a non-async closure, so it cannot contain an `await`.

enum DomainError: Error, CustomStringConvertible {
    case otherDomain
    case foreignCallee(port: String)
    var description: String {
        switch self {
        case .otherDomain: "no Near: target is in another domain"
        case let .foreignCallee(port): "port \(port): callee is in another domain"
        }
    }
}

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
    init(_ target: B, from caller: isolated some DomainMember) throws {
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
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
    init(domain: DomainHost, name: String, callee: B) throws {
        guard callee.domain === domain else { throw DomainError.foreignCallee(port: name) }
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
    func control(_ keeper: Keeper) throws -> Int {
        let near = try Near(keeper, from: self)
        return near.ask(Phase(), from: self)
    }
    #endif
    #if CASE2
    // A handle sent into a task.
    func leak(_ keeper: Keeper) throws {
        let near = try Near(keeper, from: self)
        Task.detached { _ = near.ask(Phase(), from: self) }
    }
    #endif
    #if CASE2b
    // The same, with an `await`: still refused (a non-`Sendable` handle can't be sent).
    func leak(_ keeper: Keeper) throws {
        let near = try Near(keeper, from: self)
        Task.detached { _ = await near.ask(Phase(), from: self) }
    }
    #endif
    #if CASE2c
    // Sent and then reused in the sending isolation.
    func leakAndReuse(_ keeper: Keeper) throws -> Int {
        let near = try Near(keeper, from: self)
        Task.detached { _ = near }
        return near.ask(Phase(), from: self)
    }
    #endif
    #if CASE3
    // A handle kept in the member, read from nonisolated code.
    func keep(_ keeper: Keeper) throws { kept = try Near(keeper, from: self) }
    nonisolated func peek() -> Bool { kept != nil }
    #endif
    #if CASE4
    // No `await` in a body: the body is a non-async closure.
    func awaiting(_ keeper: Keeper) throws -> Int {
        let near = try Near(keeper, from: self)
        return near.run(from: self) { _ in await Task.yield(); return 1 }
    }
    #endif
    #if CASE5
    // An operation of another callee type, asked of a Keeper handle.
    func wrongCallee(_ other: Other) throws -> Int {
        let near = try Near(other, from: self)
        return near.ask(Phase(), from: self)
    }
    #endif
    #if CASE6
    // `tell` with an operation that answers.
    func tellsAnAnswer(_ keeper: Keeper) throws {
        let near = try Near(keeper, from: self)
        near.tell(Returning(), from: self)
    }
    #endif
}

#if CASE1
// Outside code (a nonisolated, synchronous function) makes the call itself: it can't satisfy the
// `isolated` caller parameter without an `await`.
func outside(_ adapter: Adapter, _ keeper: Keeper) throws -> Int {
    let near = try Near(keeper, from: adapter)
    return near.ask(Phase(), from: adapter)
}
#endif
