// probe: swiftc
// Question (P17, #1533): why do the keeper's out-of-step reads of the port stay as they are? The
// witness (`runsSyncPhaseInTurn(of:)`), the fold flag (`recordsInTurnSyncFolds`), the profiler
// notes and `closeOutputs` are nonisolated requirements with no executor dependency; the keeper
// reads them from its (nonisolated) `init` and from the attach, off its executor. A declared call
// goes through `assumeIsolated`, so written there it would add a trap that the plain nonisolated
// call doesn't have. Run: the plain read works off the executor; the declared one traps (`-D TRAP`).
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
actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    nonisolated let recordsFolds: Bool        // a `let`, as `profilerCounters != nil` is
    var frames = 0
    init(domain: DomainHost) { self.domain = domain; self.recordsFolds = true }
}
struct RecordsFolds: DomainOp {
    typealias Callee = Adapter
    static let id = "recordsFolds"
    func perform(on callee: isolated Adapter) -> Bool { callee.recordsFolds }
}

/// The keeper's init reads the flag from a nonisolated context, before it runs on any executor.
actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    let transportRecordsFolds: Bool
    init(domain: DomainHost, adapter: Adapter) {
        self.domain = domain
        #if TRAP
        self.transportRecordsFolds = Port(domain: domain, name: "adapter", callee: adapter).ask(RecordsFolds())
        #else
        self.transportRecordsFolds = adapter.recordsFolds       // the nonisolated read, as today
        #endif
    }
}

let domain = DomainHost()
let adapter = Adapter(domain: domain)
let keeper = Keeper(domain: domain, adapter: adapter)
print("nonisolated read at init: \(keeper.transportRecordsFolds)")
