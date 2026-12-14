// probe: swiftc
// Question (P3, #1533): B calls back into A while A's step runs. Does the domain API catch it, and
// what is the exact failure mode? Also: without the domain's stepping set, what does the same
// shape do today (a plain assumeIsolated reentry)? Here only the API's answer is run: the
// refusal is a thrown `DomainError.reentry`, raised before B's body runs, and the stepping set is
// restored on the way out. A second case: a *sibling* call (A -> B, then A -> B again after the
// first returned) is not re-entry and passes.
//
// ---- prelude: a toy execution domain, identical in P1, P3 and P4 (diff the files) ----
// The shape, not the final API: an actor `DomainHost` owns the serial executor and the domain's
// bookkeeping (the stepping set, the journal); members borrow its executor; `Near` is the only
// way to call another member synchronously. `Near` is a checked handle, not a capability: it is
// explicitly not `Sendable`, yet a Near made inside a member can still be sent out (region
// isolation allows a disconnected value), so what keeps outside code from a synchronous call is
// the `isolated` caller parameter on every call, plus a same-domain check on every call.

enum DomainError: Error, CustomStringConvertible {
    case reentry(target: String)
    case otherDomain
    case replayMismatch(String)
    var description: String {
        switch self {
        case let .reentry(target): "reentry refused: \(target) is in its step"
        case .otherDomain: "no Near: target is in another domain"
        case let .replayMismatch(detail): "replay mismatch: \(detail)"
        }
    }
}

enum JournalEntry: Equatable, Sendable {
    case read(label: String, value: String)
    case output(label: String, payload: String)
}

actor DomainHost {
    enum Mode: Sendable { case live, replay }
    var mode: Mode
    var stepping: [ObjectIdentifier] = []
    var journal: [JournalEntry]
    var cursor = 0
    init(mode: Mode = .live, journal: [JournalEntry] = []) {
        self.mode = mode
        self.journal = journal
    }
    func next(expecting what: String) throws -> JournalEntry {
        guard cursor < journal.count else { throw DomainError.replayMismatch("journal ended at \(what)") }
        defer { cursor += 1 }
        return journal[cursor]
    }
}

protocol DomainMember: Actor {
    nonisolated var domain: DomainHost { get }
}

extension DomainMember {
    /// Marks this member as inside its step. Isolated to the member, so on the domain's executor.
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

    /// A recorded read: live, it runs `body` and journals the value; on replay it serves the
    /// journaled value and never runs `body`.
    func read<R: LosslessStringConvertible & Sendable>(
        _ label: String, from caller: isolated some DomainMember, _ body: @Sendable (isolated B) -> R
    ) throws -> R {
        let target = self.target
        guard target.domain === caller.domain else { throw DomainError.otherDomain }
        return try caller.domain.assumeIsolated { host in
            let id = ObjectIdentifier(target)
            if host.stepping.contains(id) { throw DomainError.reentry(target: "\(B.self)") }
            switch host.mode {
            case .live:
                host.stepping.append(id)
                defer { host.stepping.removeLast() }
                let value = target.assumeIsolated { body($0) }
                host.journal.append(.read(label: label, value: "\(value)"))
                return value
            case .replay:
                guard case let .read(l, v) = try host.next(expecting: "read \(label)"), l == label, let value = R(v) else {
                    throw DomainError.replayMismatch("expected read \(label)")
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
            if host.stepping.contains(id) { throw DomainError.reentry(target: "\(B.self)") }
            switch host.mode {
            case .live:
                host.stepping.append(id)
                defer { host.stepping.removeLast() }
                target.assumeIsolated { body($0) }
                host.journal.append(.output(label: label, payload: "\(payload)"))
            case .replay:
                let got = JournalEntry.output(label: label, payload: "\(payload)")
                let want = try host.next(expecting: "output \(label)")
                guard got == want else { throw DomainError.replayMismatch("output \(got) != journaled \(want)") }
            }
        }
    }
}

@available(*, unavailable) extension Near: Sendable {}
// ---- end of prelude ----

extension JournalEntry: CustomStringConvertible {
    var description: String {
        switch self {
        case let .read(label, value): "read(\(label)=\(value))"
        case let .output(label, payload): "output(\(label)=\(payload))"
        }
    }
}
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
        return "A: poke returned; counter=\(counter)"
    }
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
    func tryCall(_ b: B) -> String {
        do { _ = try Near(b, from: self); return "constructed" } catch { return "Outsider saw: \(error)" }
    }
}
let other = Outsider(domain: DomainHost())
print(await other.tryCall(b))
