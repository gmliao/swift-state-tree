# Bounded control on unchanged core code

Use a disposable checkout of the commit in the output header. The only file replaced is Tests/SwiftStateTurnsTests/CoreFairnessTests.swift. The test and its E/E2/E3 fixture come from 8189b07541ce005d8f9071204e3d033a3110749a. The support file on main no longer has those cases. The copy below gives its types a separate name, uses today's @TurnMachine conformance and retains main's window and grace constants for LaunchYieldTests. The earlier manual conformance failed to supply _turnMachineCheck, and omitting the two constants broke that neighboring test target. No unrelated fairness test is run.

Run the two commands shown in P1-baseline.out. The transcript starts at Swift Testing and the benchmark banner, omitting build chatter. Each chain is finite. The failing count assertion is intentional.

```swift
import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

/// #1076's failing-first tests (plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md`,
/// § Order step 1). Red at this commit, by design: the core has no yield on these paths yet, and
/// no step tripwire. The fix (§3.1–§3.3) turns them green; it waits for the plan's GO.
@Suite("Turn core: loops that reschedule themselves without a worker give the thread back (#1076)", .timeLimit(.minutes(1)))
struct CoreFairnessTests {
    /// Ends a chain that the stop never reached, so a starved run ends in bounded time instead of
    /// holding its thread for good. Small enough for a debug build to reach well inside the limit.
    static let cap = 150_000
    static let window: Duration = .milliseconds(20)
    static let grace: Duration = .milliseconds(5)

    /// The per-entry step budget the plan sets as F3's default (§3.3, `maxStepsPerEntry`), unless
    /// step 0's measurement raises it. A literal, not the core's constant: the core has none yet.
    static let entryBudget = 1_048_576

    /// A chain cap above the budget: a core without the tripwire runs the loop to it.
    static let pastTheBudget = entryBudget + 51_424

    /// E, E2 and E3 loop inside one actor entry: no yield can help, and before the tripwire
    /// nothing ends them but the fixture's own cap. The rule (§3.3): a live entry runs at most
    /// the budget's steps. Red here: the loop runs past the budget to `pastTheBudget`.
    ///
    /// The tripwire's action is Q2's (halt the core, or stop the process), behind one switch.
    /// Under a1 (halt) this test reads the halt as it stands: the chain stops at the budget.
    /// Under a2 (stop the process) it moves to an exit test on Linux, debug and release, with
    /// the diagnostic's text, when the fix lands.
    @Test("A loop inside one entry stops at the per-entry step budget",
          arguments: [BudgetChainMachine.Via.selfSend, .selfQuery, .abandonLoop])
    func loopInsideOneEntryStopsAtTheBudget(via: BudgetChainMachine.Via) async {
        let chain = BudgetChainActor()
        // Answered either way: with the chain's steps, or (a halted core) with an error.
        let run = Task { _ = try? await chain.sendAndWait(.start(cap: Self.pastTheBudget, via: via), cancellation: .cancelsCall); return true }
        guard await settled(run) else { return }
        let steps = await chain.steps
        #expect(steps <= Self.entryBudget, "\(via): one entry ran \(steps) steps, past the budget of \(Self.entryBudget)")
    }
}


// The self-rescheduling chains of #1076 (plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md`,
// §2), as a test fixture: one machine whose chain reschedules itself through one path per run,
// with no effect worker. It is the plan's probe harness (`2026-12-05-core-fairness-probes.swift`)
// moved into the test target.
//
// - B1 `.afterBatch`: a follow-up re-armed by each step (`continueBatch`).
// - B2 `.selfQueue`: a successor queued behind the chain's own unheld key.
// - C `.dueTimer`: a timer armed at `turn.now` by each step (the sleeper's wake).
// - D `.selfMail`: mail the actor's `flush` posts to its own core (the mailbox's wakes).
// - E `.selfSend`: a send the actor's `flush` makes to its own core.
// - E2 `.selfQuery`: a query the actor's `flush` makes to its own core; its answer emits again.
// - E3 `.abandonLoop`: an abandonment that restarts the key, arms a follow-up and ends the key.
//
// B1 to D reschedule through a job on the actor; E to E3 stay inside one actor entry.

@PlainData
@TurnMachine
struct BudgetChainMachine {
    @PlainData
    enum Via: Sendable, Equatable, CustomStringConvertible {
        case afterBatch
        case selfQueue
        case dueTimer
        case selfMail
        case selfSend
        case selfQuery
        case abandonLoop

        var description: String {
            switch self {
            case .afterBatch: "afterBatch"
            case .selfQueue: "selfQueue"
            case .dueTimer: "dueTimer"
            case .selfMail: "selfMail"
            case .selfSend: "selfSend"
            case .selfQuery: "selfQuery"
            case .abandonLoop: "abandonLoop"
            }
        }
    }

    enum Input: Sendable {
        case start(cap: Int, via: Via)
        case stepped
        case stop
    }

    enum Effect: Sendable {
        /// E3's gate: never launched, because the key ends in the step that armed it.
        case gate
    }

    enum Query: Sendable {
        case step
    }
    typealias Answer = Int

    @PlainData
    enum StopCause: Sendable, Equatable {
        case stop
        case cap
    }

    @PlainData
    enum Out: Sendable, Equatable {
        /// The chain's first step: the actor opens `started`.
        case first
        /// Every step on the flush-driven paths: the actor's `flush` sends or posts the next.
        case next(Via)
    }

    typealias Output = Out
    typealias Key = String
    typealias Reply = Int
    typealias FollowUpSlot = Int
    typealias Mail = Int

    static let chainKey = "chain"

    var steps: Int = 0
    var cap: Int = 0
    var via: Via = .afterBatch
    var stopped: StopCause?
    var starter: InputID?

    init() {}

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    mutating func handle(_ input: Input, _ turn: inout Turn<BudgetChainMachine>) {
        switch input {
        case .start(let cap, let via):
            self.cap = cap
            self.via = via
            starter = turn.input
            if let stopped { end(stopped, &turn); return }
            _ = turn.start(Self.chainKey)
            advance(&turn)
        case .stepped:
            advance(&turn)
        case .stop:
            if stopped == nil { end(.stop, &turn) }
        }
    }

    /// E2: one step per answer; its output makes `flush` query again.
    mutating func answer(_ query: Query, _ turn: inout Turn<BudgetChainMachine>) -> Int {
        advance(&turn)
        return steps
    }

    /// E3: the closed follow-up's abandonment is the chain's next step.
    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<BudgetChainMachine>) {
        guard via == .abandonLoop else { return }
        advance(&turn)
    }

    mutating func handleMail(_ mail: Int, _ turn: inout MailTurn<BudgetChainMachine>) {
        guard stopped == nil else { return }
        steps += 1
        if steps == 1 { turn.emit(.first, for: Self.chainKey) }
        guard steps < cap else {
            stopped = .cap
            if let starter { turn.reply(to: starter, .success(steps)) }
            turn.end(Self.chainKey)
            return
        }
        turn.emit(.next(via), for: Self.chainKey)
    }

    /// One step of the chain, then its successor through `via`.
    private mutating func advance(_ turn: inout Turn<BudgetChainMachine>) {
        guard stopped == nil else { return }
        steps += 1
        if steps == 1 { turn.emit(.first, for: Self.chainKey) }
        guard steps < cap else {
            end(.cap, &turn)
            return
        }
        switch via {
        case .afterBatch:
            _ = turn.followUp(.stepped, 0, of: Self.chainKey, .afterBatch)
        case .selfQueue:
            // Nothing holds the chain's key: the input is releasable at once (Turn.swift:207–209).
            _ = turn.queue(.stepped, behind: Self.chainKey)
        case .dueTimer:
            turn.timer(at: turn.now, for: Self.chainKey, .stepped)
        case .selfMail, .selfSend, .selfQuery:
            turn.emit(.next(via), for: Self.chainKey)
        case .abandonLoop:
            // Restart the key (ended by the previous step), arm a follow-up on it, and end it in
            // the same step: the follow-up closes unrun (`handleAbandoned(id, .keyEnded)`, Turn.swift:235).
            _ = turn.start(Self.chainKey)
            _ = turn.followUp(.stepped, 0, of: Self.chainKey, .afterWork(.gate, deadline: nil))
            turn.end(Self.chainKey)
        }
    }

    private mutating func end(_ cause: StopCause, _ turn: inout Turn<BudgetChainMachine>) {
        stopped = cause
        if let starter { turn.reply(to: starter, .success(steps)) }
        turn.end(Self.chainKey)
    }
}

/// Runs `BudgetChainMachine` on the system clock with a mailbox. `started` opens at the chain's first
/// output's flush, so a task that waits on it runs only beside a running chain.
actor BudgetChainActor: TurnActor {
    let core: TurnCore<BudgetChainMachine>
    nonisolated let mailbox: TurnMailbox<Int>?
    nonisolated let started = ChainStarted()

    init() {
        let core = TurnCore(BudgetChainMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: SystemTurnClock(), mailboxCapacity: 8)
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: BudgetChainMachine.Effect) async -> BudgetChainMachine.Input? {
        switch effect {
        case .gate: return nil
        }
    }

    func flush(_ outputs: consuming [BudgetChainMachine.Out]) {
        for output in outputs {
            switch output {
            case .first:
                started.open()
            case .next(let via):
                switch via {
                case .selfMail: _ = post(1)
                case .selfSend: send(.stepped)
                case .selfQuery: _ = query(.step)
                case .afterBatch, .selfQueue, .dueTimer, .abandonLoop: break
                }
            }
        }
    }

    var steps: Int { core.read { $0.steps } }
    var stopped: BudgetChainMachine.StopCause? { core.read { $0.stopped } }
}
```
