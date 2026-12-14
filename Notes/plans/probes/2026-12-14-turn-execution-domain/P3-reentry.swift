// probe: swiftc
// Question (P3, #1533): B calls back into A while A's step runs. Does the domain API catch it, and
// what is the exact failure mode? Also: without the domain's stepping set, what does the same
// shape do today (a plain assumeIsolated reentry)? Here only the API's answer is run: the
// refusal is a thrown `DomainError.reentry`, raised before B's body runs, and the stepping set is
// restored on the way out. A second case: a *sibling* call (A -> B, then A -> B again after the
// first returned) is not re-entry and passes.
//
// ---- prelude: a toy execution domain, identical in P1 and P3 to P10 (diff the files) ----
// The shape, not the final API: an actor `DomainHost` owns the serial executor and the domain's
// bookkeeping (the stepping and calling sets, the journal); members borrow its executor; `Near` is
// the static way to call another member synchronously. `Near` is explicitly not `Sendable`, so a
// Near made inside a member can't be sent out of it (P2 CASE2b; the check is region isolation,
// which `-typecheck` skips: compile with `-emit-sil`). Every call also takes the caller as an
// `isolated` parameter, and re-checks that both members are in one domain.

enum DomainError: Error, CustomStringConvertible {
    case reentry(target: String)
    case otherDomain
    case noCallee(String)
    case replayMismatch(String)
    var description: String {
        switch self {
        case let .reentry(target): "reentry refused: \(target) is in its step or in a call"
        case .otherDomain: "no Near: target is in another domain"
        case let .noCallee(label): "no callee for \(label) in a live run"
        case let .replayMismatch(detail): "replay mismatch: \(detail)"
        }
    }
}

enum JournalEntry: Equatable, Sendable, CustomStringConvertible {
    case read(label: String, value: String)
    case output(label: String, payload: String)
    case exchange(label: String, request: String, result: String)
    var description: String {
        switch self {
        case let .read(label, value): "read(\(label)=\(value))"
        case let .output(label, payload): "output(\(label)=\(payload))"
        case let .exchange(label, request, result): "exchange(\(label): \(request) -> \(result))"
        }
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
    init(mode: Mode = .live, journal: [JournalEntry] = []) {
        self.mode = mode
        self.journal = journal
    }
    func next(expecting what: String) throws -> JournalEntry {
        guard cursor < journal.count else { throw DomainError.replayMismatch("journal ended, the step called \(what)") }
        defer { cursor += 1 }
        return journal[cursor]
    }
    /// A replay's end: every journaled call must have been made.
    func finish() throws {
        guard cursor == journal.count else {
            throw DomainError.replayMismatch("\(journal.count - cursor) journaled call(s) never made, the next is \(journal[cursor])")
        }
    }
    func busy(_ id: ObjectIdentifier) -> Bool { stepping.contains(id) || calling.contains(id) }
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

    /// A recorded read: live, it runs `body` and journals the value; on replay it serves the
    /// journaled value and never runs `body`.
    func read<R: LosslessStringConvertible & Sendable>(
        _ label: String, from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> R
    ) throws -> R {
        let target = self.target
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            if host.busy(id) { throw DomainError.reentry(target: "\(B.self)") }
            switch host.mode {
            case .live:
                host.calling.append(id)
                defer { host.calling.removeLast() }
                let value = target.assumeIsolated { body($0) }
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
        let target = self.target
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            if host.busy(id) { throw DomainError.reentry(target: "\(B.self)") }
            switch host.mode {
            case .live:
                host.calling.append(id)
                defer { host.calling.removeLast() }
                target.assumeIsolated { body($0) }
                host.journal.append(.output(label: label, payload: "\(payload)"))
            case .replay:
                let got = JournalEntry.output(label: label, payload: "\(payload)")
                let want = try host.next(expecting: "output \(label)")
                guard got == want else { throw DomainError.replayMismatch("the step made \(got), the journal has \(want)") }
            }
        }
    }

    /// An exchange: effects on the callee and a value back. Live, it runs `body` and journals the
    /// request and the result; on replay it compares the request with the journal, serves the
    /// result, and never runs `body`.
    func exchange<R: LosslessStringConvertible & Sendable>(
        _ label: String, _ request: some LosslessStringConvertible & Sendable,
        from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> R
    ) throws -> R {
        let target = self.target
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            if host.busy(id) { throw DomainError.reentry(target: "\(B.self)") }
            switch host.mode {
            case .live:
                host.calling.append(id)
                defer { host.calling.removeLast() }
                let result = target.assumeIsolated { body($0) }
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
    /// a segment, and the body may call back out to the caller (P7).
    func enter<R: Sendable>(
        from caller: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R
    ) throws -> R {
        let target = self.target
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            if host.busy(id) { throw DomainError.reentry(target: "\(B.self)") }
            host.stepping.append(id)
            defer { host.stepping.removeLast() }
            return try target.assumeIsolated { try body($0) }
        }
    }
}

@available(*, unavailable) extension Near: Sendable {}
// ---- end of prelude ----
actor A: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var counter = 0
    var b: B? = nil
    init(domain: DomainHost) { self.domain = domain }
    func attach(_ b: B) { self.b = b }
    func bump() { counter += 1 }
    /// A's step: calls B, and B's body calls back into A through its own Near.
    func step() throws -> String {
        beginStep(); defer { endStep() }
        guard let b else { return "no b" }
        let nearB = try Near(b, from: self)
        let me = self
        do {
            try nearB.output("poke", 1, from: self) { b in
                // Inside B's body, on the shared executor, A's step is still open.
                do {
                    let backToA = try Near(me, from: b)
                    try backToA.output("callback", 2, from: b) { a in a.bump() }
                } catch {
                    b.note = "B saw: \(error)"
                }
            }
        } catch {
            return "A saw: \(error)"
        }
        // The same B called a second time in the one step: a sibling call, not re-entry.
        try nearB.output("poke2", 2, from: self) { b in b.note += " | poke2 ran" }
        return "A: poke returned; counter=\(counter)"
    }
    /// A handle may leave the member as its `sending` result (its last use here).
    func makeHandle(_ b: B) throws -> sending Near<B> { try Near.handoff(b, from: self) }
    func noteFromB() -> String { counter == 0 ? "A counter untouched" : "A counter=\(counter)" }
}

actor B: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var note = ""
    init(domain: DomainHost) { self.domain = domain }
    func readNote() -> String { note }
}

let domain = DomainHost()
let a = A(domain: domain)
let b = B(domain: domain)
await a.attach(b)
print(try await a.step())
print(await b.readNote())
print(await a.noteFromB())
print("stepping set empty after: \(await domain.stepping.isEmpty)")
print("journal: \(await domain.journal.map(\.description))")

// Sibling calls: not re-entry.
let a2 = A(domain: domain)
await a2.attach(b)
print(try await a2.step())
print(try await a2.step())

// Cross-domain: a Near from a member of one domain to a member of another is refused, at run
// time, before any body runs (the domain is a value, so this can't be a compile error).
actor Outsider: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    init(domain: DomainHost) { self.domain = domain }
    /// A handle made in domain 1, used here (domain 2): the per-call domain check refuses it.
    func useForeign(_ near: sending Near<B>) -> String {
        do { _ = try near.read("x", from: self) { _ in 0 }; return "foreign handle ran" } catch { return "foreign handle: \(error)" }
    }
    func tryCall(_ b: B) -> String {
        do { _ = try Near(b, from: self); return "constructed" } catch { return "Outsider saw: \(error)" }
    }
}
let other = Outsider(domain: DomainHost())
print(await other.tryCall(b))

print(await other.useForeign(try await a.makeHandle(b)))
