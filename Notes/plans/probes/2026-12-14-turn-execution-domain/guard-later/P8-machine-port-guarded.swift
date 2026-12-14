// probe: swiftc
// Question (P8, #1533): how does a machine step, which is synchronous nonisolated value-type
// code, reach a member through the domain? The machine (`Machine.step`) takes no isolated
// parameter and calls a `Port`; the keeper actor's own isolated method runs it. The port takes the
// same typed operation and runs the same checks as `Near.ask` (admission, the leaf rule, the
// post-body liveness check, one journal entry per call). Compiles clean at Swift 6 with no unsafe
// annotation; the executor is checked at run time, in one place (the off-executor trap is
// `-D TRAP`: see P11's `.out`).
//
// ---- prelude: a toy execution domain, identical in P1 and P3 to P16 (diff the files) ----
// The shape, not the final API: an actor `DomainHost` owns the serial executor and the domain's
// bookkeeping (the stepping and calling sets, the journal, the land's failure); members borrow its
// executor; `Near` is the static way to reach another member synchronously. `Near` is explicitly
// not `Sendable`, so a Near made inside a member can't be sent out of it (P2 CASE2b; the check is
// region isolation, which `-typecheck` skips: compile with `-emit-sil`). Every call also takes
// the caller as an `isolated` parameter, and re-checks that both members are in one domain.
import Synchronization

enum DomainError: Error, CustomStringConvertible {
    case reentry(target: String)
    case leaf(caller: String)
    case landEnded(String)
    case otherDomain
    case foreignCallee(port: String)
    case undeclared(String)
    case noCallee(String)
    case replayMismatch(String)
    var description: String {
        switch self {
        case let .reentry(target): "reentry refused: \(target) is in its step or in a call"
        case let .leaf(caller): "refused: \(caller) is running as a callee's body, which may not call"
        case let .landEnded(why): "land ended: \(why)"
        case .otherDomain: "no Near: target is in another domain"
        case let .foreignCallee(port): "port \(port): callee is in another domain"
        case let .undeclared(what): "refused: \(what)"
        case let .noCallee(label): "no callee for \(label) in a live run"
        case let .replayMismatch(detail): "replay mismatch: \(detail)"
        }
    }
}

enum JournalEntry: Equatable, Sendable, CustomStringConvertible {
    case read(label: String, value: String)
    case output(label: String, payload: String)
    case exchange(label: String, request: String, result: String)
    case failure(String)
    var description: String {
        switch self {
        case let .read(label, value): "read(\(label)=\(value))"
        case let .output(label, payload): "output(\(label)=\(payload))"
        case let .exchange(label, request, result): "exchange(\(label): \(request) -> \(result))"
        case let .failure(reason): "failure(\(reason))"
        }
    }
}

/// What the domain tells the owner about a refusal: the reason and its context. The domain
/// reports; the owner (the keeper) decides what each context needs.
struct RefusalReport: Sendable {
    let reason: String
    /// Whether the machine member (the keeper) was in its step when the refusal was made.
    let machineInStep: Bool
}

/// What a land's owner (the keeper) installs, once. Called by the domain itself, outside every
/// member's guard, synchronously and without `await`. The toy owner follows the keeper's table
/// (`refusesDuringStep`, `refuseNestedQuery`): the gate closes in every context; in the machine's
/// step nothing is posted (the step fails on the sentinel's cause, and a post would give that
/// cause a second consumer); outside it the failure is posted and the keeper woken.
final class RefusalOwner: Sendable {
    let gateCloses = Mutex(0)
    let posts = Mutex(0)
    let reasons = Mutex<[String]>([])
    func refused(_ report: RefusalReport) {
        gateCloses.withLock { $0 += 1 }
        if !report.machineInStep { posts.withLock { $0 += 1 } }
        reasons.withLock { $0.append(report.reason) }
    }
    var summary: String { "gate closed \(gateCloses.withLock { $0 })x, posted \(posts.withLock { $0 })x" }
}

actor DomainHost {
    enum Mode: Sendable { case live, replay }
    var mode: Mode
    /// Members whose machine step runs (the keeper's, a member's own).
    var stepping: [ObjectIdentifier] = []
    /// Members whose body, run for another member's call, is on the stack.
    var calling: [ObjectIdentifier] = []
    var journal: [JournalEntry]
    var cursor = 0
    /// Set by the first refusal: the land is over, every later call fails at once.
    var landFailure: String?
    let owner: RefusalOwner?
    /// The machine member (the keeper): it reaches other members only with `tell` and `ask`: not
    /// `enter` (an unjournaled effect) and not `segment` (guarded access for workers).
    var machine: ObjectIdentifier?
    /// The leaf rule (a callee's body may not call); a probe turns it off to show what it prevents.
    var enforcesLeaf = true
    init(mode: Mode = .live, journal: [JournalEntry] = [], owner: RefusalOwner? = nil) {
        self.mode = mode
        self.journal = journal
        self.owner = owner
    }
    func next(expecting what: String) throws -> JournalEntry {
        guard cursor < journal.count else { throw DomainError.replayMismatch("journal ended, the step called \(what)") }
        defer { cursor += 1 }
        if case let .failure(reason) = journal[cursor] { throw DomainError.landEnded(reason) }
        return journal[cursor]
    }
    /// A replay's end: every journaled call must have been made.
    func finish() throws {
        guard cursor == journal.count else {
            throw DomainError.replayMismatch("\(journal.count - cursor) journaled call(s) never made, the next is \(journal[cursor])")
        }
    }
    func busy(_ id: ObjectIdentifier) -> Bool { stepping.contains(id) || calling.contains(id) }
    func isLeaf(_ id: ObjectIdentifier) -> Bool { enforcesLeaf && calling.contains(id) }
    func declareMachine(_ id: ObjectIdentifier) { machine = id }
    func setLeafRule(_ on: Bool) { enforcesLeaf = on }
    /// The one refusal route: record a terminal outcome, run the owner's effects, end the land,
    /// and hand back the error. The caller never gets to decide what the refusal means.
    func refuse(_ error: DomainError) -> DomainError {
        if landFailure == nil {
            landFailure = "\(error)"
            journal.append(.failure("\(error)"))
            owner?.refused(RefusalReport(reason: "\(error)", machineInStep: machine.map { stepping.contains($0) } ?? !stepping.isEmpty))
        }
        return error
    }
    /// The checks every call makes first, in order: land alive, target not busy, caller not a leaf.
    func admit(target: ObjectIdentifier, targetName: String, caller: ObjectIdentifier, callerName: String) throws {
        if let why = landFailure { throw DomainError.landEnded(why) }
        if busy(target) { throw refuse(.reentry(target: targetName)) }
        if isLeaf(caller) { throw refuse(.leaf(caller: callerName)) }
    }
    /// After a body ran: a refusal made inside it ended the land; its answer must not be journaled.
    func checkAlive() throws {
        if let why = landFailure { throw DomainError.landEnded(why) }
    }
}

protocol DomainMember: Actor {
    nonisolated var domain: DomainHost { get }
}

extension DomainMember {
    /// Marks this member as inside its machine step. Isolated to the member, so on the domain's executor.
    func beginStep() { domain.assumeIsolated { $0.stepping.append(ObjectIdentifier(self)) } }
    func endStep() { domain.assumeIsolated { _ = $0.stepping.popLast() } }
}

/// A checked handle on a member of the caller's own domain. A call takes the caller as an
/// `isolated` parameter, so only code running on a member's executor can make one (outside code
/// reaches a member only through an `await`, which is a hop, not a synchronous call).
struct Near<B: DomainMember> {
    fileprivate let target: B
    init(_ target: B, from caller: isolated some DomainMember) throws {
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        self.target = target
    }
    fileprivate init(unchecked target: B) { self.target = target }

    /// The deliberate escape: a handle made for another member to hold, returned `sending`. An
    /// ordinary `init` result stays in the caller's isolation (P2 CASE2b, CASE2c); the per-call
    /// domain check below still applies wherever this handle ends up (P3).
    static func handoff(_ target: B, from caller: isolated some DomainMember) throws -> sending Near<B> {
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return Near(unchecked: target)
    }

    /// Guarded segment access: the target's own work in a segment (a flow worker's act on the
    /// adapter). It refuses a busy target and an ended land, and marks nothing: the target is not
    /// "in its step" and not "in a call", so a keeper entry made from inside it may call back
    /// into it (P12). Not journaled: it is not a call out of a replayed machine.
    func segment<R: Sendable>(
        from caller: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R
    ) throws -> R {
        let target = self.target, callerName = "\(type(of: caller))"
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            try host.admit(target: ObjectIdentifier(target), targetName: "\(B.self)", caller: ObjectIdentifier(caller), callerName: callerName)
            if host.machine == ObjectIdentifier(caller) {
                throw host.refuse(.undeclared("\(callerName) is the machine: it reaches other members with tell and ask, not segment"))
            }
            let result = try target.assumeIsolated { try body($0) }
            try host.checkAlive()
            return result
        }
    }

    /// A recorded read: live, it runs `body` and journals the value; on replay it serves the
    /// journaled value and never runs `body`.
    func read<R: LosslessStringConvertible & Sendable>(
        _ label: String, from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> R
    ) throws -> R {
        let target = self.target, callerName = "\(type(of: caller))"
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            try host.admit(target: id, targetName: "\(B.self)", caller: ObjectIdentifier(caller), callerName: callerName)
            switch host.mode {
            case .live:
                host.calling.append(id)
                defer { host.calling.removeLast() }
                let value = target.assumeIsolated { body($0) }
                try host.checkAlive()
                host.journal.append(.read(label: label, value: "\(value)"))
                return value
            case .replay:
                let entry = try host.next(expecting: "read \(label)")
                guard case let .read(l, v) = entry, l == label, let value = R(v) else {
                    throw DomainError.replayMismatch("the step called read \(label), the journal has \(entry)")
                }
                return value
            }
        }
    }

    /// An output: live, it runs `body` and journals the payload; on replay it compares the
    /// payload with the journal and never runs `body`. Returns nothing: an answer would be a read.
    func output(
        _ label: String, _ payload: some LosslessStringConvertible & Sendable,
        from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> Void
    ) throws {
        let target = self.target, callerName = "\(type(of: caller))"
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            try host.admit(target: id, targetName: "\(B.self)", caller: ObjectIdentifier(caller), callerName: callerName)
            switch host.mode {
            case .live:
                host.calling.append(id)
                defer { host.calling.removeLast() }
                target.assumeIsolated { body($0) }
                try host.checkAlive()
                host.journal.append(.output(label: label, payload: "\(payload)"))
            case .replay:
                let got = JournalEntry.output(label: label, payload: "\(payload)")
                let want = try host.next(expecting: "output \(label)")
                guard got == want else { throw DomainError.replayMismatch("the step made \(got), the journal has \(want)") }
            }
        }
    }

    /// An exchange (the `ask` kind of the plan): effects on the callee and a value back. Live, it
    /// runs `body` and journals the request and the result; on replay it compares the request with
    /// the journal, serves the result, and never runs `body`.
    func exchange<R: LosslessStringConvertible & Sendable>(
        _ label: String, _ request: some LosslessStringConvertible & Sendable,
        from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> R
    ) throws -> R {
        let target = self.target, callerName = "\(type(of: caller))"
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            try host.admit(target: id, targetName: "\(B.self)", caller: ObjectIdentifier(caller), callerName: callerName)
            switch host.mode {
            case .live:
                host.calling.append(id)
                defer { host.calling.removeLast() }
                let result = target.assumeIsolated { body($0) }
                try host.checkAlive()
                host.journal.append(.exchange(label: label, request: "\(request)", result: "\(result)"))
                return result
            case .replay:
                let entry = try host.next(expecting: "exchange \(label)")
                guard case let .exchange(l, q, r) = entry, l == label, q == "\(request)", let result = R(r) else {
                    throw DomainError.replayMismatch("the step made exchange \(label)(\(request)), the journal has \(entry)")
                }
                return result
            }
        }
    }

    /// A keeper entry (the adapter into the replayed machine): `body` runs as the target's step.
    /// Refused when the target is in its step or in a call; allowed when the caller itself is in
    /// a segment, and the body may call back out to the caller (P7, P12).
    func enter<R: Sendable>(
        from caller: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R
    ) throws -> R {
        let target = self.target, callerName = "\(type(of: caller))"
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            try host.admit(target: id, targetName: "\(B.self)", caller: ObjectIdentifier(caller), callerName: callerName)
            if host.machine == ObjectIdentifier(caller) {
                throw host.refuse(.undeclared("\(callerName) is the machine: it reaches other members with tell and ask, not enter"))
            }
            host.stepping.append(id)
            defer { host.stepping.removeLast() }
            let result = try target.assumeIsolated { try body($0) }
            try host.checkAlive()
            return result
        }
    }
}

/// A typed operation: the request IS the operation, so the journaled request can't differ from
/// what the callee performs. `id` names the operation (not a type name), `target` is the callee's
/// logical name; both are part of what a comparison would check, with the plain-data fields.
protocol DomainOp: Sendable, LosslessStringConvertible {
    associatedtype Callee: DomainMember
    associatedtype Answer: LosslessStringConvertible & Sendable
    static var id: String { get }
    func perform(on callee: isolated Callee) -> Answer
}
extension Near {
    /// `ask`: the typed form of an exchange. The journal label is `id@target`.
    func ask<Op: DomainOp>(_ op: Op, from caller: isolated some DomainMember) throws -> Op.Answer where Op.Callee == B {
        try exchange("\(Op.id)@\(B.self)", op, from: caller) { op.perform(on: $0) }
    }
}

@available(*, unavailable) extension Near: Sendable {}
// ---- end of prelude ----
// ---- port block: the dynamic layer, identical in P8 and P9 ----
// Machine code is synchronous value-type code with no isolated parameter, so it can't use `Near`'s
// static form. It holds a `Port`: a Sendable value with a logical name and an optional callee.
// The call checks the executor at run time (`assumeIsolated` on the domain, in one place).
struct Port<B: DomainMember>: Sendable {
    let domain: DomainHost
    let name: String
    let callee: B?          // nil in a headless keeper (a #612 input): nothing to call
    let holder: ObjectIdentifier   // the member whose machine holds this port (for the leaf check)
    let holderName: String

    /// Checked construction: a callee of another domain is refused here, by name (the port's).
    init(domain: DomainHost, name: String, callee: B?, holder: some DomainMember) throws {
        if let callee, callee.domain !== domain { throw DomainError.foreignCallee(port: name) }
        self.domain = domain; self.name = name; self.callee = callee
        self.holder = ObjectIdentifier(holder); self.holderName = "\(type(of: holder))"
    }

    /// The same typed operation and the same checks as `Near.ask` (admission, leaf rule, the
    /// post-body liveness check, one journal entry per call).
    func ask<Op: DomainOp>(_ op: Op) throws -> Op.Answer where Op.Callee == B {
        let callee = self.callee, holder = self.holder, holderName = self.holderName, name = self.name
        return try domain.assumeIsolated { host in
            guard let callee else { throw DomainError.noCallee("\(name).\(Op.id)") }
            let id = ObjectIdentifier(callee)
            try host.admit(target: id, targetName: name, caller: holder, callerName: holderName)
            host.calling.append(id)
            defer { host.calling.removeLast() }
            let answer = callee.assumeIsolated { op.perform(on: $0) }
            try host.checkAlive()
            host.journal.append(.exchange(label: "\(Op.id)@\(name)", request: "\(op)", result: "\(answer)"))
            return answer
        }
    }
}
// ---- end of port block ----
actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var frames = 0
    var third: Adapter? = nil
    func setThird(_ a: Adapter) { third = a }
    init(domain: DomainHost) { self.domain = domain }
    func runSyncPhase(_ includeSync: Bool) -> Int { frames += includeSync ? 2 : 1; return frames }
}

struct RunSyncPhase: DomainOp {
    typealias Callee = Adapter
    static let id = "runSyncPhase"
    let includeSync: Bool
    init(includeSync: Bool) { self.includeSync = includeSync }
    init?(_ text: String) { guard text.hasPrefix("includeSync="), let b = Bool(String(text.dropFirst(12))) else { return nil }; includeSync = b }
    var description: String { "includeSync=\(includeSync)" }
    func perform(on callee: isolated Adapter) -> Int { callee.runSyncPhase(includeSync) }
}

/// The machine: a value, synchronous, no isolation of its own.
struct Machine {
    var total = 0
    mutating func step(adapter: Port<Adapter>, includeSync: Bool) throws {
        total += try adapter.ask(RunSyncPhase(includeSync: includeSync))
    }
}

actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var machine = Machine()
    var port: Port<Adapter>? = nil
    init(domain: DomainHost) { self.domain = domain }
    func wire(_ callee: Adapter?) throws { port = try Port(domain: domain, name: "adapter", callee: callee, holder: self) }
    func askCatching() throws -> Int {
        beginStep(); defer { endStep() }
        return try port!.ask(CatchingOp())
    }
    func step(includeSync: Bool) throws -> Int {
        beginStep(); defer { endStep() }
        try machine.step(adapter: port!, includeSync: includeSync)   // synchronous, same executor
        return machine.total
    }
}

let owner = RefusalOwner()
let domain = DomainHost(owner: owner)
let adapter = Adapter(domain: domain)
let keeper = Keeper(domain: domain)
try await keeper.wire(adapter)
print("step 1: total \(try await keeper.step(includeSync: true))")
print("step 2: total \(try await keeper.step(includeSync: false))")
print("journal: \(await domain.journal.map(\.description))")

// A callee of another domain is refused when the port is made, by the port's name.
do { _ = try Port(domain: domain, name: "adapter", callee: Adapter(domain: DomainHost()), holder: keeper) } catch { print("foreign callee: \(error)") }

// A refusal inside the callee's body that the body catches still ends the land: the call fails
// and its success is not journaled (the check after the body, as in `Near`).
let domain2 = DomainHost(owner: RefusalOwner())
let adapter2 = Adapter(domain: domain2)
let keeper2 = Keeper(domain: domain2)
try await keeper2.wire(adapter2)
await adapter2.setThird(adapter2)
struct CatchingOp: DomainOp {
    typealias Callee = Adapter
    static let id = "catching"
    init() {}
    init?(_ text: String) { self.init() }
    var description: String { "-" }
    func perform(on callee: isolated Adapter) -> Int {
        // The body calls the keeper's step member back through a Near and swallows the refusal.
        guard let third = callee.third else { return -1 }
        return (try? Near(third, from: callee).read("inner", from: callee) { $0.frames }) ?? -2
    }
}
do { _ = try await keeper2.askCatching() } catch { print("caught inside the body, the call still fails: \(error)") }
print("journal 2: \(await domain2.journal.map(\.description))")

#if TRAP
// Off the domain's executor: a plain nonisolated call of the machine.
func offExecutor(_ port: Port<Adapter>) throws {
    var m = Machine()
    try m.step(adapter: port, includeSync: true)
}
try offExecutor(try Port(domain: domain, name: "adapter", callee: adapter, holder: keeper))
print("unreachable")
#endif
