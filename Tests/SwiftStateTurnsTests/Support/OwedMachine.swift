import Foundation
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
    /// A timer under `key` at `seconds`, whose step owes "timer `label`".
    case timer(String, seconds: Int64, key: String = "t")
    /// A reply to the step's caller (`sendAndWait`).
    case reply(Int)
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
        case .done(let label):
            // A clean completion step that calls the step hook (#1694 round 2): it owes nothing.
            if label == "clean" { StepHooks.duringStep?() } else { turn.owe("done \(label)") }
        case .timerFired(let label):
            // A clean taken deadline that calls `OwedTimerHook.hook` (#1694 H-A): it owes nothing.
            // The timer's sleeper is a detached task, so a task-local hook doesn't reach it.
            if label == "clean" { OwedTimerHook.hook?() } else { turn.owe("timer \(label)") }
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
        // #1694 H5: a mail step whose hook queues a send to this core, which steps in the take's
        // segment and emits (a mail step can't emit itself).
        if mail == "earlyNote" { OwedTimerHook.mailHook?() }
        // R16: mail that closes the timer's key, which invalidates a head taken for it.
        if mail == "endTimer" { turn.end("t") }
    }

    private func run(_ ops: [OwedOp], _ turn: inout Turn<OwedMachine>) {
        for op in ops {
            switch op {
            case .owe(let label): turn.owe(label)
            case .note(let label): turn.emit(label, for: Self.outKey)
            case .run(let label): turn.run(.work(label))
            case .timer(let label, let seconds, let key):
                // A timer needs its key live.
                if !turn.isLive(key) { _ = turn.start(key) }
                turn.timer(at: .seconds(seconds), for: key, .timerFired(label))
            case .reply(let value):
                if let caller = turn.input { turn.reply(to: caller, .success(value)) }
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
    enum HookAction: Sendable { case none, recordOwedList, postOnce(after: [String], mail: String), sendSelf, querySelf }
    private var hookAction: HookAction = .none
    /// R2: the owed list as each hook saw it.
    private(set) var seenInHook: [[String]] = []

    /// #1743: a hold on the owed hand-off.
    nonisolated let owedHold = OwedHold()
    /// #1743: per non-empty hand-off, the settle and quiescence waiters registered at it.
    private(set) var waitersAtHandOff: [String] = []
    /// #1743: the next non-empty hand-off begins a host work item and keeps it open.
    var beginsHostWorkInRunOwed = false
    var handOffHostWork: HostWork?
    nonisolated let handOffCategory = HostWorkCategory()
    /// #1743: host work begun by "begin:<name>" commands, by name.
    nonisolated let namedWork = NamedHostWork()
    /// #1743: the next empty hand-off begins host work of this name (the fixtures otherwise
    /// begin work only for a non-empty list).
    var beginsOnEmptyHandOff: String?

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
        // #1743: the waiters still registered when a non-empty list is handed off.
        if !owed.isEmpty { waitersAtHandOff.append("settle=\(core.settleWaiters.count) quiescence=\(core.quiescenceWaiters.count)") }
        // #1743: the first non-empty hand-off blocks this actor's thread until released.
        if !owed.isEmpty { owedHold.holdIfArmed(fixture) }
        // #1743: a command that launches host work (as a join answer's owed Task does).
        if !owed.isEmpty, beginsHostWorkInRunOwed {
            beginsHostWorkInRunOwed = false
            handOffHostWork = beginHostWork(category: handOffCategory)
        }
        // #1743: "begin:<name>" begins host work of `name`'s category, one command at a time.
        for command in owed where command.hasPrefix("begin:") { namedWork.begin(String(command.dropFirst(6)), on: self) }
        if owed.isEmpty, let name = beginsOnEmptyHandOff {
            beginsOnEmptyHandOff = nil
            namedWork.begin(name, on: self)
        }
        switch hookAction {
        case .none: break
        case .recordOwedList: seenInHook.append(core.owed)
        case .postOnce(let after, let mail):
            if owed == after { _ = post(mail) }
        case .sendSelf:
            // R9 (a): a command entering its own core traps in a debug build (0a C5).
            hookAction = .none
            send(.script([.owe("re-entered")]))
        case .querySelf:
            // R9 (g): a command's query of its own core, which a root's drain hands off with
            // the core still in its segment: the check runs before the in-segment fast path.
            hookAction = .none
            _ = query([.owe("re-entered")])
        }
    }

    func setHookAction(_ action: HookAction) { hookAction = action }

    /// R16: the next timer wake posts "endTimer" before its take, so the take steps it.
    func postEndTimerAtNextWake() {
        var posted = false
        // `post` is nonisolated: the hook runs inside `timerWoke`, before its take.
        core.hooks.onTimerWakeForTesting = { [weak self] stale in
            guard !stale, !posted else { return }
            posted = true
            _ = self?.post("endTimer")
        }
    }

    /// R16: the timer row's actor: the owed lists handed off, as text.
    var handOffsText: [String] { handOffs.map { "\($0)" } }

    /// R12: stages a command outside any step, so the next entry begins with a non-empty list.
    func stageOutsideAnyEntry(_ command: String) { core.owed.append(command) }

    /// Whether the core holds a timer for `key` now (the test machine's own pin: its `.timer` op
    /// must arm under a live key, since `Turn.timer` does nothing for a key that isn't live).
    func timerArmed(_ key: String) -> Bool { core.rt.timers[key] != nil }
}

extension OwedActor {
    /// #1743: the settle registration opens "registered".
    func openOnSettleRegistration() {
        let fixture = self.fixture
        core.hooks.onQuiescenceRegistrationForTesting = { fixture.open("registered") }
    }
    func settle(_ check: @escaping @Sendable (TurnSettleView<OwedMachine>) -> String?) async -> String? { await waitForSettle(check) }
    func armHostWorkInRunOwed() { beginsHostWorkInRunOwed = true }
    /// Whether the host work the hand-off began is still open (begun and not ended).
    var handOffHostWorkOpen: Bool { handOffHostWork != nil }
    func endHandOffHostWork() { if let work = handOffHostWork { endHostWork(work); handOffHostWork = nil } }
    func category(_ name: String) -> HostWorkCategory { namedWork.category(name) }
    func endWork(_ name: String) { namedWork.end(name, on: self) }
    var settleWaiterCount: Int { core.settleWaiters.count }
    func beginOnNextEmptyHandOff(_ name: String) { beginsOnEmptyHandOff = name }
}
