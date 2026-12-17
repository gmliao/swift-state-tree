import Testing
@testable import SwiftStateTurns

// A machine that owes its host commands (#546 B3-1c 0a): each op of a script runs in one step,
// and `OwedActor` records every `runOwed` hand-off beside every flush, in one trace.

@PlainData
indirect enum OwedOp: Sendable {
    /// `turn.owe(label)`.
    case owe(String)
    /// An output whose flush records "flush `label`".
    case note(String)
    /// `turn.run(.work(label))`: its completion steps `.done(label)`, which owes "done `label`".
    case run(String)
    /// A timer under key "t" at `seconds`, whose step owes "timer `label`".
    case timer(String, seconds: Int64)
    /// `turn.close()`: later sends are refused `.closed`.
    case close
    /// Calls the task-local `StepHooks.duringStep` (a collaborator the step calls).
    case hook
}

@PlainData
@TurnMachine
struct OwedMachine {
    enum Input: Sendable {
        case script([OwedOp])
        case done(String)
        case timerFired(String)
    }

    enum Effect: Sendable {
        case work(String)
    }

    typealias Output = String
    typealias Key = String
    typealias Reply = Int
    typealias Mail = String
    typealias Query = [OwedOp]
    typealias Answer = Int
    typealias Owed = String

    static let outKey = "out"

    var steps: Int = 0

    init() {}

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    mutating func handle(_ input: Input, _ turn: inout Turn<OwedMachine>) {
        steps += 1
        _ = turn.isLive(Self.outKey) ? false : turn.start(Self.outKey)
        switch input {
        case .script(let ops): run(ops, &turn)
        case .done(let label): turn.owe("done \(label)")
        case .timerFired(let label): turn.owe("timer \(label)")
        }
    }

    mutating func answer(_ query: [OwedOp], _ turn: inout Turn<OwedMachine>) -> Int {
        steps += 1
        _ = turn.isLive(Self.outKey) ? false : turn.start(Self.outKey)
        run(query, &turn)
        return steps
    }

    mutating func handleMail(_ mail: String, _ turn: inout MailTurn<OwedMachine>) {
        steps += 1
        turn.owe("mail \(mail)")
    }

    private func run(_ ops: [OwedOp], _ turn: inout Turn<OwedMachine>) {
        for op in ops {
            switch op {
            case .owe(let label): turn.owe(label)
            case .note(let label): turn.emit(label, for: Self.outKey)
            case .run(let label): turn.run(.work(label))
            case .timer(let label, let seconds):
                // A timer needs its key live.
                if !turn.isLive("t") { _ = turn.start("t") }
                turn.timer(at: .seconds(seconds), for: "t", .timerFired(label))
            case .close: turn.close()
            case .hook: StepHooks.duringStep?()
            }
        }
    }
}

/// Runs `OwedMachine` on a test clock with a mailbox. `trace` holds "flush …" and "owed […]"
/// lines in the order they happened; `hookAction` runs inside `runOwed`, after it records.
actor OwedActor: TurnActor {
    let core: TurnCore<OwedMachine>
    nonisolated let mailbox: TurnMailbox<String>?
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    private(set) var trace: [String] = []
    private(set) var handOffs: [[String]] = []
    /// What a command does in the hook (R2, R17): a plain value, so the hook stays testable
    /// without a closure crossing isolation.
    enum HookAction: Sendable { case none, recordOwedList, postOnce(after: [String], mail: String), sendSelf }
    private var hookAction: HookAction = .none
    /// R2: the owed list as each hook saw it.
    private(set) var seenInHook: [[String]] = []

    init(fixture: Fixture = Fixture()) {
        let clock = TestClock(fixture: fixture)
        let core = TurnCore(OwedMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: clock, mailboxCapacity: 8)
        self.fixture = fixture
        self.clock = clock
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: OwedMachine.Effect) async -> OwedMachine.Input? {
        switch effect {
        case .work(let label):
            fixture.open("performed \(label)")
            return .done(label)
        }
    }

    func flush(_ outputs: consuming [String]) {
        let batch: [String] = outputs
        for label in batch { trace.append("flush \(label)") }
    }

    func runOwed(_ owed: [String]) {
        handOffs.append(owed)
        trace.append("owed \(owed)")
        // An event per command, so a row waits on the command it expects, not on time.
        for command in owed { fixture.open("owed \(command)") }
        switch hookAction {
        case .none: break
        case .recordOwedList: seenInHook.append(core.owed)
        case .postOnce(let after, let mail):
            if owed == after { _ = post(mail) }
        case .sendSelf:
            // R9 (a): a command entering its own core traps in a debug build (0a C5).
            hookAction = .none
            send(.script([.owe("re-entered")]))
        }
    }

    func setHookAction(_ action: HookAction) { hookAction = action }

    /// R12: stages a command outside any step, so the next entry begins with a non-empty list.
    func stageOutsideAnyEntry(_ command: String) { core.owed.append(command) }

    /// Whether the core holds a timer for `key` now (the test machine's own pin: its `.timer` op
    /// must arm under a live key, since `Turn.timer` does nothing for a key that isn't live).
    func timerArmed(_ key: String) -> Bool { core.rt.timers[key] != nil }
}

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
