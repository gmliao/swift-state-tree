// probe: swiftc
// Question (P8, #1533): how does a machine step, which is synchronous nonisolated value-type
// code, make a declared call? The machine (`Machine.step`) takes no isolated parameter and calls a
// `Port`; the keeper actor's own isolated method runs it. The port is a `Sendable` value, checked
// at construction (a callee of another domain is refused by the port's name); the executor is
// checked at run time by the `assumeIsolated` it makes, exactly as today. Called off the domain's
// executor it traps (`-D TRAP`: the run is in P11's `.out`).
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
actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var frames = 0
    init(domain: DomainHost) { self.domain = domain }
    func runSyncPhase(_ includeSync: Bool) -> Int { frames += includeSync ? 2 : 1; return frames }
}
struct RunSyncPhase: DomainOp {
    typealias Callee = Adapter
    static let id = "runSyncPhase"
    let includeSync: Bool
    func perform(on callee: isolated Adapter) -> Int { callee.runSyncPhase(includeSync) }
}

/// The machine: a value, synchronous, no isolation of its own.
struct Machine {
    var total = 0
    mutating func step(adapter: Port<Adapter>, includeSync: Bool) {
        total += adapter.ask(RunSyncPhase(includeSync: includeSync))
    }
}

actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var machine = Machine()
    let port: Port<Adapter>
    init(domain: DomainHost, port: Port<Adapter>) { self.domain = domain; self.port = port }
    func step(includeSync: Bool) -> Int {
        machine.step(adapter: port, includeSync: includeSync)   // synchronous, same executor
        return machine.total
    }
}

let domain = DomainHost()
let adapter = Adapter(domain: domain)
let keeper = Keeper(domain: domain, port: try Port(domain: domain, name: "adapter", callee: adapter))
print("step 1: total \(await keeper.step(includeSync: true))")
print("step 2: total \(await keeper.step(includeSync: false))")

// A callee of another domain is refused when the port is made, by the port's name.
do { _ = try Port(domain: domain, name: "adapter", callee: Adapter(domain: DomainHost())) } catch { print("foreign callee: \(error)") }

#if TRAP
func offExecutor(_ port: Port<Adapter>) {
    var m = Machine()
    m.step(adapter: port, includeSync: true)
}
offExecutor(try Port(domain: domain, name: "adapter", callee: adapter))
print("unreachable")
#endif
