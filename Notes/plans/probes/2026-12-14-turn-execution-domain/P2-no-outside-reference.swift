// Question (P2, #1533): can code outside the domain make a synchronous call? Each CASEn below
// is one attempt; the file is compiled once per case with
// `swiftc -swift-version 6 -emit-sil -o /dev/null -D CASEn` (`-emit-sil`, not `-typecheck`: region
// isolation, which decides CASE2b, runs only when SIL is made). CASE0 is the control (compiles).
// CASE1, CASE2, CASE2b and CASE3 must not compile.
// CASE4 is the cross-domain attempt, which compiles and is refused at run time (P3's last lines).
// No `// probe: swiftc` marker on purpose: the rerun script would take the expected failures for
// failures; the commands and diagnostics are in P2-no-outside-reference.out.
//
// ---- prelude: a toy execution domain, identical in P1, P3 and P4 (diff the files) ----
// The shape, not the final API: an actor `DomainHost` owns the serial executor and the domain's
// bookkeeping (the stepping set, the journal); members borrow its executor; `Near` is the only
// way to call another member synchronously. `Near` is explicitly not `Sendable`, so a Near made
// inside a member can't be sent out of it (P2 CASE2b; the check is region isolation, which
// `-typecheck` skips: compile with `-emit-sil`). Every call also takes the caller as an
// `isolated` parameter, and re-checks that both members are in one domain.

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
actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var phase = 0
    func ask() -> Int { phase += 1; return phase }
    init(domain: DomainHost) { self.domain = domain }
}

actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var kept: Near<Keeper>? = nil
    init(domain: DomainHost) { self.domain = domain }

    #if CASE0
    // Control: inside a member's isolation a Near is made and used.
    func control(_ keeper: Keeper) throws -> Int {
        let near = try Near(keeper, from: self)
        return try near.read("phase", from: self) { $0.ask() }
    }
    #endif

    #if CASE3
    // A Near kept in the member's state is isolated to the member; a nonisolated reader can't use it.
    func keep(_ keeper: Keeper) throws { kept = try Near(keeper, from: self) }
    nonisolated func peek() -> Bool { kept != nil }
    #endif
}

#if CASE1
// Outside code (a nonisolated, synchronous function) makes the call itself: it can't satisfy
// the `isolated` caller parameter without an `await`.
func outside(_ adapter: Adapter, _ keeper: Keeper) throws -> Int {
    let near = try Near(keeper, from: adapter)
    return try near.read("phase", from: adapter) { $0.ask() }
}
#endif

#if CASE2
// A Near made inside a member is handed to a task, which calls it with no `await`.
extension Adapter {
    func leak(_ keeper: Keeper) throws {
        let near = try Near(keeper, from: self)
        Task.detached { _ = try? near.read("phase", from: self) { $0.ask() } }
    }
}
#endif

#if CASE2b
// The same leak, with an `await`: still refused. A non-`Sendable` Near can't be sent into the
// task at all (`-typecheck` alone passes this case; `-emit-sil` refuses it).
extension Adapter {
    func leak(_ keeper: Keeper) throws {
        let near = try Near(keeper, from: self)
        Task.detached { _ = try? await near.read("phase", from: self) { $0.ask() } }
    }
}
#endif
