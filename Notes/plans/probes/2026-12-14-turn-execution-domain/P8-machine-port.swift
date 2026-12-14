// probe: swiftc
// Question (P8, #1533 MF6): how does a machine step, which is synchronous nonisolated value-type
// code, reach a member through the domain? Here the machine (`Machine.step`) takes no isolated
// parameter and calls a `Port`; the keeper actor's own isolated method runs it. Compiles clean at
// Swift 6 with no unsafe annotation; the executor is checked at run time, in one place.
// (The off-executor trap is P8's second half, `-D TRAP`: see the .out.)
//
// ---- prelude: a toy execution domain, identical in P1 and P3 to P15 (diff the files) ----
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
    case undeclared(String)
    case noCallee(String)
    case replayMismatch(String)
    var description: String {
        switch self {
        case let .reentry(target): "reentry refused: \(target) is in its step or in a call"
        case let .leaf(caller): "refused: \(caller) is running as a callee's body, which may not call"
        case let .landEnded(why): "land ended: \(why)"
        case .otherDomain: "no Near: target is in another domain"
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

/// What a land's owner (the keeper) installs: the effects of a refused call that the domain cannot
/// know (close the output gate, set the sentinel, wake the owner). Called by the domain itself,
/// outside every member's guard, synchronously, so no busy member can block it.
final class RefusalOwner: Sendable {
    let gateClosed = Mutex(false)
    let reasons = Mutex<[String]>([])
    func refused(_ reason: String) {
        gateClosed.withLock { $0 = true }
        reasons.withLock { $0.append(reason) }
    }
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
    /// The replayed machine (the keeper): it may not `enter` another member, only `tell` and `ask`.
    var replayed: ObjectIdentifier?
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
    func declareReplayed(_ id: ObjectIdentifier) { replayed = id }
    func setLeafRule(_ on: Bool) { enforcesLeaf = on }
    /// The one refusal route: record a terminal outcome, run the owner's effects, end the land,
    /// and hand back the error. The caller never gets to decide what the refusal means.
    func refuse(_ error: DomainError) -> DomainError {
        if landFailure == nil {
            landFailure = "\(error)"
            journal.append(.failure("\(error)"))
            owner?.refused("\(error)")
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
        let target = self.target
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            if let why = host.landFailure { throw DomainError.landEnded(why) }
            if host.busy(ObjectIdentifier(target)) { throw host.refuse(.reentry(target: "\(B.self)")) }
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
            if host.replayed == ObjectIdentifier(caller) {
                throw host.refuse(.undeclared("\(callerName) is the replayed machine: it reaches other members with tell and ask, not enter"))
            }
            host.stepping.append(id)
            defer { host.stepping.removeLast() }
            let result = try target.assumeIsolated { try body($0) }
            try host.checkAlive()
            return result
        }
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
    let callee: B?          // nil in a headless (replay) keeper: nothing to call

    /// Checked construction: a callee of another domain is refused here, by name, not by a trap later.
    init(domain: DomainHost, name: String, callee: B?) throws {
        if let callee, callee.domain !== domain { throw DomainError.otherDomain }
        self.domain = domain; self.name = name; self.callee = callee
    }

    func exchange<R: LosslessStringConvertible & Sendable>(
        _ label: String, _ request: some LosslessStringConvertible & Sendable, _ body: @Sendable (isolated B) -> R
    ) throws -> R {
        let callee = self.callee
        return try domain.assumeIsolated { host in
            switch host.mode {
            case .live:
                guard let callee else { throw DomainError.noCallee("\(name).\(label)") }
                let id = ObjectIdentifier(callee)
                if let why = host.landFailure { throw DomainError.landEnded(why) }
                if host.busy(id) { throw host.refuse(.reentry(target: name)) }
                host.calling.append(id)
                defer { host.calling.removeLast() }
                let result = callee.assumeIsolated { body($0) }
                host.journal.append(.exchange(label: "\(name).\(label)", request: "\(request)", result: "\(result)"))
                return result
            case .replay:
                let entry = try host.next(expecting: "\(name).\(label)")
                guard case let .exchange(l, q, r) = entry, l == "\(name).\(label)", q == "\(request)", let result = R(r) else {
                    throw DomainError.replayMismatch("the step made \(name).\(label)(\(request)), the journal has \(entry)")
                }
                return result
            }
        }
    }
}
// ---- end of port block ----
actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var frames = 0
    init(domain: DomainHost) { self.domain = domain }
    func runSyncPhase(_ includeSync: Bool) -> Int { frames += includeSync ? 2 : 1; return frames }
}

/// The machine: a value, synchronous, no isolation of its own.
struct Machine {
    var total = 0
    mutating func step(adapter: Port<Adapter>, includeSync: Bool) throws {
        total += try adapter.exchange("runSyncPhase", includeSync) { $0.runSyncPhase(includeSync) }
    }
}

actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var machine = Machine()
    let adapter: Port<Adapter>
    init(domain: DomainHost, adapter: Port<Adapter>) { self.domain = domain; self.adapter = adapter }
    func step(includeSync: Bool) throws -> Int {
        beginStep(); defer { endStep() }
        try machine.step(adapter: adapter, includeSync: includeSync)   // synchronous, same executor
        return machine.total
    }
}

let domain = DomainHost()
let adapter = Adapter(domain: domain)
let keeper = Keeper(domain: domain, adapter: try Port(domain: domain, name: "adapter", callee: adapter))
print("step 1: total \(try await keeper.step(includeSync: true))")
print("step 2: total \(try await keeper.step(includeSync: false))")
print("journal: \(await domain.journal.map(\.description))")

// A callee of another domain is refused when the port is made, by name (not by a trap at the first call).
do { _ = try Port(domain: domain, name: "adapter", callee: Adapter(domain: DomainHost())) } catch { print("foreign callee: \(error)") }

#if TRAP
// Off the domain's executor: a plain nonisolated call of the machine.
func offExecutor(_ port: Port<Adapter>) throws {
    var m = Machine()
    try m.step(adapter: port, includeSync: true)
}
try offExecutor(try Port(domain: domain, name: "adapter", callee: adapter))
print("unreachable")
#endif
