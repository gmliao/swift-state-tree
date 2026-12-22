import Synchronization
import Testing
@testable import SwiftStateTurns

/// `OwedMachine` bound to a turn domain (R6, R7, R9): members share the domain's executor, so one
/// member's step can cross into another synchronously (`enter`). `trace` holds "flush …" and
/// "owed […]" lines; `onRunOwedCross` runs inside `runOwed` (R9 (c): a command entering another
/// member).
actor OwedMember: TurnActor, DomainMember {
    let core: TurnCore<OwedMachine>
    nonisolated let domain: TurnDomain
    nonisolated let mailbox: TurnMailbox<String>?
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    private(set) var trace: [String] = []
    private(set) var handOffs: [[String]] = []
    private(set) var refused: [[String]] = []
    private var crossOnRunOwed: (member: OwedMember, post: Bool)?
    private var onCommand: (@Sendable () -> Void)?
    private var peer: OwedMember?

    /// #1743: per non-empty hand-off, the settle and quiescence waiters registered at it.
    private(set) var waitersAtHandOff: [String] = []
    var beginsHostWorkInRunOwed = false
    var handOffHostWork: HostWork?
    nonisolated let handOffCategory = HostWorkCategory()
    /// #1743 MF: host work begun by "begin:<name>" commands, by name.
    nonisolated let namedWork = NamedHostWork()
    /// #1743 MF: an "endPeer:<name>" command ends this member's work peer's work of `name`.
    private var workPeer: OwedMember?

    init(_ domain: TurnDomain, fixture: Fixture = Fixture()) {
        self.domain = domain
        self.fixture = fixture
        let clock = TestClock(fixture: fixture)
        self.clock = clock
        let core = TurnCore(OwedMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: clock, mailboxCapacity: 8)
        core.bind(to: domain)
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: OwedMachine.Effect) async -> OwedMachine.Input? {
        switch effect {
        case .work(let label):
            // #1694 H-A: mail posted before the completion arrives, so the completion's entry
            // takes it (its wake is held by `holdMailWakes`).
            if label == "clean", let mail = postBeforeCompletion.withLock({ $0 }) { _ = post(mail) }
            return .done(label)
        }
    }

    func flush(_ outputs: consuming [String]) {
        let batch: [String] = outputs
        for label in batch {
            trace.append("flush \(label)")
            // R13: a published output whose flush sends to this member again: inside the
            // deferred batch it queues, and the batch closure reruns the segment.
            if label == "resend" { send(.script([.owe("rerun"), .note("after")])) }
            // R13's empty case: the rerun owes nothing, and still hands off once.
            if label == "resendEmpty" { send(.script([.note("after empty")])) }
            // R9 (g): published inside this member's batch closure (its segment flag set): the
            // peer's entry, a send during the drain, hands its command off at once.
            if label == "enterPeer", let peer { peer.enter { $0.send(.script([.owe("peer")])) } }
        }
    }

    func runOwed(_ owed: [String]) {
        handOffs.append(owed)
        trace.append("owed \(owed)")
        for command in owed { fixture.open("owed \(command)") }
        // #1743: the waiters still registered when a non-empty list is handed off.
        if !owed.isEmpty { waitersAtHandOff.append("settle=\(core.settleWaiters.count) quiescence=\(core.quiescenceWaiters.count)") }
        if !owed.isEmpty, beginsHostWorkInRunOwed {
            beginsHostWorkInRunOwed = false
            handOffHostWork = beginHostWork(category: handOffCategory)
        }
        for command in owed where command.hasPrefix("begin:") { namedWork.begin(String(command.dropFirst(6)), on: self) }
        for command in owed where command.hasPrefix("endPeer:") {
            let name = String(command.dropFirst(8))
            workPeer?.enter { $0.endWork(name) }
        }
        if let body = onCommand, !owed.isEmpty {
            onCommand = nil
            body()
        }
        if let cross = crossOnRunOwed, !owed.isEmpty {
            crossOnRunOwed = nil
            if cross.post {
                // R9 (e): a post to another member's mailbox is no entry: allowed.
                _ = cross.member.post("from command")
            } else {
                // R9 (c): a command entering another member of its domain traps (0a C5).
                cross.member.assumeIsolated { $0.send(.script([.owe("crossed")])) }
            }
        }
    }

    func refusedOwed(_ dropped: [String]) {
        refused.append(dropped)
        trace.append("refused \(dropped)")
    }

    func crossInto(_ other: OwedMember, post: Bool = false) { crossOnRunOwed = (other, post) }
    /// Runs `body` inside the next `runOwed` that carries a command (R9 (b), (f), (g)).
    func onNextCommand(_ body: @escaping @Sendable () -> Void) { onCommand = body }
    func setPeer(_ other: OwedMember) { peer = other }
    func setWorkPeer(_ other: OwedMember) { workPeer = other }
    func category(_ name: String) -> HostWorkCategory { namedWork.category(name) }
    func endWork(_ name: String) { namedWork.end(name, on: self) }
    var settleWaiterCount: Int { core.settleWaiters.count }

    /// Runs `body` on this member synchronously, from another member's step.
    nonisolated func enter(_ body: (isolated OwedMember) -> Void) { assumeIsolated(body) }

    /// A step on this member that calls `body` while it runs.
    func outer(owing: String? = nil, _ body: @escaping @Sendable () -> Void) {
        StepHooks.$duringStep.withValue(body) { send(.script((owing.map { [.owe($0)] } ?? []) + [.hook])) }
    }

    /// One entry with two steps outside a segment (#1694 round 2): `send` runs `.work("clean")`,
    /// whose completion entry steps `.done("clean")`, a clean step that calls `body`; the entry
    /// then runs its segment, which takes the mailbox. The worker is a `Task` made inside this
    /// scope, so it inherits the task-local hook, and so does its `complete` on this actor.
    func cleanCompletion(_ body: @escaping @Sendable () -> Void) {
        StepHooks.$duringStep.withValue(body) { send(.script([.run("clean")])) }
    }

    /// #1694 H-A: what `perform(.work("clean"))` posts before it returns.
    nonisolated let postBeforeCompletion = Mutex<String?>(nil)

    /// #1694 H-A: mailbox wakes wait for "release wakes", so a completion's entry takes the
    /// mail its worker posted.
    func holdMailWakes() {
        let fixture = self.fixture
        core.hooks.onEdgeWakeHoldForTesting = { { await fixture.wait("release wakes") } }
    }

    /// #1694 H-A: the next live timer wake posts `mail` before its take, so the take steps it.
    func postAtNextWake(_ mail: String) {
        var posted = false
        core.hooks.onTimerWakeForTesting = { [weak self] stale in
            guard !stale, !posted else { return }
            posted = true
            _ = self?.post(mail)
        }
    }

    /// R10's observer on the domain's executor: a caller on this member waits for `other`'s
    /// reply, then reads what `other`'s `runOwed` wrote.
    func waitThenRead(_ other: OwedMember) async -> [[String]] {
        _ = try? await other.sendAndWait(.script([.owe("waited"), .reply(1)]), cancellation: .ignoresCancel)
        return await other.handOffs
    }

    var owedRefusedCount: Int { core.stats.owedRefused }
}

/// A member whose machine keeps `Owed == Never` (R9 (f)): C5 holds for it too, because the
/// flag it checks is its domain's.
actor NeverOwingMember: TurnActor, DomainMember {
    let core: TurnCore<DemoMachine>
    nonisolated let domain: TurnDomain
    init(_ domain: TurnDomain) {
        let core = TurnCore(DemoMachine(), queueLimit: 16, maxReleasesPerBatch: 8, clock: TestClock(fixture: Fixture()))
        core.bind(to: domain)
        self.core = core
        self.domain = domain
    }

    @concurrent nonisolated func perform(_ effect: DemoMachine.Effect) async -> DemoMachine.Input? { nil }
    func flush(_ outputs: consuming [Int]) {}
    nonisolated func enter(_ body: (isolated NeverOwingMember) -> Void) { assumeIsolated(body) }
}

extension OwedMember {
    /// #1743: the settle registration opens "registered".
    func openOnSettleRegistration() {
        let fixture = self.fixture
        core.hooks.onQuiescenceRegistrationForTesting = { fixture.open("registered") }
    }
    func settle(_ check: @escaping @Sendable (TurnSettleView<OwedMachine>) -> String?) async -> String? { await waitForSettle(check) }
    func armHostWorkInRunOwed() { beginsHostWorkInRunOwed = true }
    var handOffHostWorkOpen: Bool { handOffHostWork != nil }
    func endHandOffHostWork() { if let work = handOffHostWork { endHostWork(work); handOffHostWork = nil } }
}
