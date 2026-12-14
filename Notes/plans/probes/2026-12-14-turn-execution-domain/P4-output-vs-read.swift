// probe: swiftc
// Question (P4, #1533 / #612): is a recorded read served from the record on a toy replay, and is
// an output compared and not run? Live: Cart reads Pricer.price (a recorded read) and charges
// Pricer.charge(total) (an output). Replay 1: the same Cart on a Pricer whose price differs and
// whose charge log must stay empty: the read is served from the journal, the outputs match, the
// Pricer is never touched. Replay 2: a Cart with a changed computation: the first output
// differs from the journal and the replay stops there, naming it.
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
actor Pricer: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    var price: Int
    var charged: [Int] = []
    var touched = 0
    init(domain: DomainHost, price: Int) { self.domain = domain; self.price = price }
    func currentPrice() -> Int { touched += 1; return price }
    func charge(_ total: Int) { touched += 1; charged.append(total) }
    func summary() -> String { "price=\(price) charged=\(charged) touched=\(touched)" }
}

actor Cart: DomainMember {
    nonisolated let domain: DomainHost
    nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
    let pricer: Pricer
    let surcharge: Int
    enum Variant: Sendable { case normal, omitsCharge, extraRead, readsAfterCharge }
    let variant: Variant
    init(domain: DomainHost, pricer: Pricer, surcharge: Int = 0, variant: Variant = .normal) {
        self.domain = domain; self.pricer = pricer; self.surcharge = surcharge; self.variant = variant
    }
    /// One step: a recorded read, a pure computation, an output.
    func step(qty: Int) throws {
        beginStep(); defer { endStep() }
        let near = try Near(pricer, from: self)
        if variant == .readsAfterCharge {
            let total = 0 * qty + surcharge
            try near.output("charge", total, from: self) { p in p.charge(total) }
            _ = try near.read("price", from: self) { p in p.currentPrice() }
            return
        }
        let price = try near.read("price", from: self) { p in p.currentPrice() }
        if variant == .extraRead { _ = try near.read("price", from: self) { p in p.currentPrice() } }
        let total = price * qty + surcharge
        if variant != .omitsCharge { try near.output("charge", total, from: self) { p in p.charge(total) } }
    }
}

func run(_ title: String, host: DomainHost, price: Int, surcharge: Int, variant: Cart.Variant = .normal, replay: Bool = true) async {
    let pricer = Pricer(domain: host, price: price)
    let cart = Cart(domain: host, pricer: pricer, surcharge: surcharge, variant: variant)
    do {
        for qty in [2, 3] { try await cart.step(qty: qty) }
        if replay { try await host.finish() }
        print("\(title): ok, pricer \(await pricer.summary())")
    } catch {
        print("\(title): stopped: \(error); pricer \(await pricer.summary())")
    }
}

let live = DomainHost(mode: .live)
await run("live", host: live, price: 10, surcharge: 0, replay: false)
let journal = await live.journal
print("journal: \(journal.map(\.description))")

await run("replay 1 (same cart, pricer price=999)", host: DomainHost(mode: .replay, journal: journal), price: 999, surcharge: 0)
await run("replay 2 (cart changed: surcharge 1)", host: DomainHost(mode: .replay, journal: journal), price: 999, surcharge: 1)

// A replay's calls must match the journal one for one: an extra call, an omitted call, a reordered call.
await run("replay 3 (cart makes an extra read)", host: DomainHost(mode: .replay, journal: journal), price: 999, surcharge: 0, variant: .extraRead)
await run("replay 4 (cart omits its output)", host: DomainHost(mode: .replay, journal: journal), price: 999, surcharge: 0, variant: .omitsCharge)
await run("replay 5 (cart reorders: output, then read)", host: DomainHost(mode: .replay, journal: journal), price: 999, surcharge: 0, variant: .readsAfterCharge)
// Exhaustion: the cart stops after one step; the second step's journaled calls are never made.
do {
    let host = DomainHost(mode: .replay, journal: journal)
    let cart = Cart(domain: host, pricer: Pricer(domain: host, price: 999))
    try await cart.step(qty: 2)
    try await host.finish()
    print("replay 6: ok")
} catch { print("replay 6 (cart stops after one step): \(error)") }
