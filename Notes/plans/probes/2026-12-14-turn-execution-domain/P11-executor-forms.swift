// Question (P11, #1533): `DomainMember.unownedExecutor`. What does each way of getting it wrong
// do? Compiled and run once per case with `swiftc -swift-version 6 -D CASE -o bin` then `./bin`.
// Not rerun by CI (some cases trap). FORWARDED: the actor declares `domain.unownedExecutor` (runs).
// OMITTED: declares nothing (the actor's own executor). EXTENSION_ONLY: a protocol-extension
// default instead of the actor's own declaration (runs: this is how members get it). WRONG:
// declares another domain's executor. The same-domain check at construction does not catch
// OMITTED or WRONG (they share the `domain` value); a lint on `unownedExecutor` declarations does.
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
actor Caller: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    init(domain: DomainHost) { self.domain = domain }
    func call(_ callee: Callee) throws -> Int {
        let near = try Near(callee, from: self)
        return near.run(from: self) { $0.n }
    }
}

#if FORWARDED
actor Callee: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var n = 7
    init(domain: DomainHost) { self.domain = domain }
}
#elseif OMITTED
actor Callee: DomainMember {
    nonisolated let domain: DomainHost
    var n = 7
    init(domain: DomainHost) { self.domain = domain }
}
#elseif EXTENSION_ONLY
extension DomainMember { nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor } }
actor Callee: DomainMember {
    nonisolated let domain: DomainHost
    var n = 7
    init(domain: DomainHost) { self.domain = domain }
}
#elseif WRONG
actor Callee: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated let other = DomainHost()
    nonisolated var unownedExecutor: UnownedSerialExecutor { other.unownedExecutor }
    var n = 7
    init(domain: DomainHost) { self.domain = domain }
}
#endif

let domain = DomainHost()
print("n = \(try await Caller(domain: domain).call(Callee(domain: domain)))")
