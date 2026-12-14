// probe: swiftc
// Question (P7, #1533): a stepping set that marks the whole body of a call refuses the legitimate
// chain adapter segment -> keeper entry (its step) -> a call back out to the adapter. Does this
// API (the keeper is `stepping`, the adapter is not, a callee is `calling` only while its body
// runs) allow that chain and refuse the recursive ones?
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
actor Adapter: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var keeper: Keeper? = nil
    var frames = 0
    init(domain: DomainHost) { self.domain = domain }
    func attach(_ k: Keeper) { keeper = k }
    func runSyncPhase(_ includeSync: Bool) -> Int { frames += includeSync ? 2 : 1; return frames }

    /// The adapter's segment (not a machine step) enters the keeper: its query step calls out.
    func syncTurnNow() throws -> String {
        guard let keeper else { return "no keeper" }
        let near = try Near(keeper, from: self)
        return try near.enter(from: self) { k in try k.queryStep(recursive: false) }
    }
    /// The same entry, but the keeper's step calls the adapter, whose body enters the keeper again.
    func recursiveQuery() throws -> String {
        guard let keeper else { return "no keeper" }
        let near = try Near(keeper, from: self)
        return try near.enter(from: self) { k in try k.queryStep(recursive: true) }
    }
    /// The adapter's own machine step calls the keeper: the keeper's callback into the adapter is re-entry.
    func ownStepThenKeeper() throws -> String {
        beginStep(); defer { endStep() }
        guard let keeper else { return "no keeper" }
        let near = try Near(keeper, from: self)
        return try near.enter(from: self) { k in try k.queryStep(recursive: false) }
    }
}

actor Keeper: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var adapter: Adapter? = nil
    init(domain: DomainHost) { self.domain = domain }
    func attach(_ a: Adapter) { adapter = a }
    /// Runs as the keeper's step (it was entered with `enter`): calls the adapter synchronously.
    func queryStep(recursive: Bool) throws -> String {
        guard let adapter else { return "no adapter" }
        let near = try Near(adapter, from: self)
        if recursive {
            let me = self
            return try near.exchange("runSyncPhase", false, from: self) { a in
                do { return "unexpected: \(try Near(me, from: a).enter(from: a) { _ in 1 })" } catch { return "inner: \(error)" }
            }
        }
        let frames = try near.exchange("runSyncPhase", true, from: self) { a in a.runSyncPhase(true) }
        return "keeper step ran, adapter frames=\(frames)"
    }
}

let domain = DomainHost()
let adapter = Adapter(domain: domain)
let keeper = Keeper(domain: domain)
await adapter.attach(keeper)
await keeper.attach(adapter)
for (title, run) in [("chain: adapter segment -> keeper step -> adapter call", { try await adapter.syncTurnNow() }),
                     ("recursive: keeper step -> adapter call -> keeper entry", { try await adapter.recursiveQuery() }),
                     ("adapter step -> keeper step -> adapter call", { try await adapter.ownStepThenKeeper() })] {
    do { print("\(title): \(try await run())") } catch { print("\(title): refused: \(error)") }
}
let steppingEmpty = await domain.stepping.isEmpty
let callingEmpty = await domain.calling.isEmpty
print("stepping and calling empty after: \(steppingEmpty && callingEmpty)")
print("journal: \(await domain.journal.map(\.description))")
