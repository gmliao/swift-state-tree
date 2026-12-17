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
    private(set) var trace: [String] = []
    private(set) var handOffs: [[String]] = []
    private(set) var refused: [[String]] = []
    private var crossOnRunOwed: (member: OwedMember, post: Bool)?

    init(_ domain: TurnDomain, fixture: Fixture = Fixture()) {
        self.domain = domain
        self.fixture = fixture
        let core = TurnCore(OwedMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture), mailboxCapacity: 8)
        core.bind(to: domain)
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: OwedMachine.Effect) async -> OwedMachine.Input? { nil }

    func flush(_ outputs: consuming [String]) {
        let batch: [String] = outputs
        for label in batch {
            trace.append("flush \(label)")
            // R13: a published output whose flush sends to this member again: inside the
            // deferred batch it queues, and the batch closure reruns the segment.
            if label == "resend" { send(.script([.owe("rerun"), .note("after")])) }
        }
    }

    func runOwed(_ owed: [String]) {
        handOffs.append(owed)
        trace.append("owed \(owed)")
        for command in owed { fixture.open("owed \(command)") }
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

    /// Runs `body` on this member synchronously, from another member's step.
    nonisolated func enter(_ body: (isolated OwedMember) -> Void) { assumeIsolated(body) }

    /// A step on this member that calls `body` while it runs.
    func outer(_ body: @escaping @Sendable () -> Void) {
        StepHooks.$duringStep.withValue(body) { send(.script([.hook])) }
    }

    var owedRefusedCount: Int { core.stats.owedRefused }
}
