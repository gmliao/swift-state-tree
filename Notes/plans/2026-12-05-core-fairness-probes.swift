// Failing-first probes P1–P5 of Notes/plans/2026-12-05-core-fairness-beyond-workers.md (#1076),
// with rev 2's oracle (Review r1 MF7, r2 MF-3).
//
// Each case runs a chain on a turn core that reschedules itself through one path #1074's worker
// budget doesn't cover. Beside it:
//   - a stopper task that opens a ready latch before the chain starts, then sends `.stop` 20 ms
//     after the chain's first step. A run whose stopper never reported ready within 1 s is
//     `inconclusive`, not starved;
//   - an independent bystander actor that pings itself every 1 ms; its pings while the chain runs
//     are the measure of whether anything else got the thread;
//   - the worker width: `activeProcessorCount`, the CPUs the process may use (Linux
//     `Cpus_allowed_list`) and `LIBDISPATCH_COOPERATIVE_POOL_STRICT`, printed with the result.
//     `taskset -c 0` is one CPU, not one thread; the strict pool on macOS is one thread.
// A fair core lets the stop step: the chain ends `.stop`. A starved one ends at its cap (`.cap`).
// The verdict line reads the stop, the cap and the bystander together.
//
// Paths (the plan's §2):
//   .afterBatch  (B1) each step arms its own `.afterBatch` follow-up: a chain of `continueBatch` jobs;
//   .selfQueue   (B2) each step `turn.queue`s its successor behind the chain's unheld key;
//   .dueTimer    (C)  each step arms a timer at `turn.now`: the sleeper's wake loop with no sleep;
//   .selfMail    (D)  each step's `flush` posts mail to its own core: mailbox wakes;
//   .selfSend    (E)  each step's `flush` sends to its own core: one segment that never ends;
//   .selfQuery   (E2) each answer emits an output whose `flush` queries the same core again:
//                     a loop at constant depth through `drainProducts`, in one segment;
//   .abandonLoop (E3) each abandonment restarts the key, arms an `.afterWork` follow-up and ends
//                     the key before its gate launches: the close queues the next abandonment,
//                     which the same segment pops.
// History (plan rev 5, Probes: the stopper variant per run). Runs 1 (244ba6ed) and 2 (4629cb5e)
// of this probe, before #1076's fix: B1–D ended `.cap` on one CPU and `.stop` on the default
// pool; E, E2 and E3 ended `.cap` on every pool. This harness's default-pool `.stop` doesn't hold
// for `CoreFairnessTests`' harness (1076-red2: `selfQueue` and `selfMail` red there), and its
// ready latch shows that the stopper ran, not that its 20 ms sleep was armed while the chain ran.
// Its `#expect` is a diagnostic: the verdict line is the result. After the fix, B1–D are gated
// by the code PR's tests (plan §4). E, E2 and E3 are #1088's; this plan adds no tripwire.
//
// Run: copy into Tests/SwiftStateTurnsTests/ on a throwaway probe branch, build once, then each
// path alone, under an out-of-process bound (a `.ignoresCancel` start can't be ended by
// `.timeLimit`):
//   timeout 120 taskset -c 0 swift test --skip-build --filter "CoreFairnessProbe/<path>"
//   timeout 120 swift test --skip-build --filter "CoreFairnessProbe/<path>"
// for each of afterBatch, selfQueue, dueTimer, selfMail, selfSend, selfQuery, abandonLoop, 3 runs
// each. On macOS (not the Mac build slot: a cloud or CI macOS host), the one-thread run is
//   LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --skip-build --filter "CoreFairnessProbe/<path>"
// Report every run's `P1076` line and the exit status (124 = the bound fired).
// Self-contained: it uses nothing from the target's Support folder. Not part of the repository's tests.

import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

@PlainData
struct SelfChainMachine: TurnMachine {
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

    mutating func handle(_ input: Input, _ turn: inout Turn<SelfChainMachine>) {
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
    mutating func answer(_ query: Query, _ turn: inout Turn<SelfChainMachine>) -> Int {
        advance(&turn)
        return steps
    }

    /// E3: the closed follow-up's abandonment is the chain's next step.
    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<SelfChainMachine>) {
        guard via == .abandonLoop else { return }
        advance(&turn)
    }

    mutating func handleMail(_ mail: Int, _ turn: inout MailTurn<SelfChainMachine>) {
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
    private mutating func advance(_ turn: inout Turn<SelfChainMachine>) {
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

    private mutating func end(_ cause: StopCause, _ turn: inout Turn<SelfChainMachine>) {
        stopped = cause
        if let starter { turn.reply(to: starter, .success(steps)) }
        turn.end(Self.chainKey)
    }
}

/// Opened once by the chain's first step; a waiter parks until then.
final class SelfChainStarted: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !isOpen else { return [] }
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        toResume.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

actor SelfChainActor: TurnActor {
    let core: TurnCore<SelfChainMachine>
    nonisolated let mailbox: TurnMailbox<Int>?
    nonisolated let started = SelfChainStarted()

    init() {
        let core = TurnCore(SelfChainMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: SystemTurnClock(), mailboxCapacity: 8)
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: SelfChainMachine.Effect) async -> SelfChainMachine.Input? {
        switch effect {
        case .gate: return nil
        }
    }

    func flush(_ outputs: consuming [SelfChainMachine.Out]) {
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
    var stopped: SelfChainMachine.StopCause? { core.read { $0.stopped } }
}

/// Pings itself every 1 ms while running; the count is the bystander's progress.
actor SelfChainBystander {
    private(set) var pings = 0
    func ping() { pings += 1 }
}

/// The worker width this process runs with, as a printable line.
func selfChainWorkerWidth() -> String {
    let active = ProcessInfo.processInfo.activeProcessorCount
    var allowed = "n/a"
    if let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
       let line = status.split(separator: "\n").first(where: { $0.hasPrefix("Cpus_allowed_list:") }) {
        allowed = line.dropFirst("Cpus_allowed_list:".count).trimmingCharacters(in: .whitespaces)
    }
    let strict = ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] ?? "unset"
    return "activeCPUs=\(active) allowedCPUs=\(allowed) strictPool=\(strict)"
}

@Suite("Probe: core loops that reschedule without a worker give the thread back (#1076)", .timeLimit(.minutes(1)))
struct CoreFairnessProbe {
    /// Small enough for a debug build to reach well inside the time limit on every path.
    static let cap = 150_000

    // One test per path, so each runs alone: `--filter CoreFairnessProbe/afterBatch` and so on.
    @Test("B1: a self-arming .afterBatch follow-up") func afterBatch() async { await starved(via: .afterBatch) }
    @Test("B2: a successor queued behind the chain's own unheld key") func selfQueue() async { await starved(via: .selfQueue) }
    @Test("C: a timer armed at turn.now by each step") func dueTimer() async { await starved(via: .dueTimer) }
    @Test("D: mail a flush posts to its own core") func selfMail() async { await starved(via: .selfMail) }
    @Test("E: a send a flush makes to its own core") func selfSend() async { await starved(via: .selfSend) }
    @Test("E2: a query a flush makes to its own core, answered with another output") func selfQuery() async { await starved(via: .selfQuery) }
    @Test("E3: an abandonment that re-arms and closes a follow-up on its own key") func abandonLoop() async { await starved(via: .abandonLoop) }

    /// A stop sent 20 ms after the chain starts must step before the chain's cap.
    private func starved(via: SelfChainMachine.Via) async {
        let chain = SelfChainActor()
        let stopperReady = SelfChainStarted()
        let stopper = Task.detached {
            stopperReady.open()
            await chain.started.wait()
            // wall-clock: the stopper is the bystander under test; it only has to run while the chain does
            do { try await safeTaskSleep(for: .milliseconds(20)) } catch { return }
            await chain.send(SelfChainMachine.Input.stop)
        }
        defer { stopper.cancel() }
        let bystander = SelfChainBystander()
        let pinger = Task.detached {
            while !Task.isCancelled {
                await bystander.ping()
                // wall-clock: the bystander's cadence; its count, not its timing, is read
                do { try await safeTaskSleep(for: .milliseconds(1)) } catch { return }
            }
        }
        defer { pinger.cancel() }
        // The ready latch, bounded: a stopper that never ran makes the run inconclusive.
        let ready = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await stopperReady.wait(); return true }
            group.addTask {
                // wall-clock: the latch's bound only
                try? await safeTaskSleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        let pingsBefore = await bystander.pings
        let clock = ContinuousClock()
        let begin = clock.now
        let answered = (try? await chain.sendAndWait(.start(cap: Self.cap, via: via), cancellation: .ignoresCancel)) != nil
        let elapsed = clock.now - begin
        let pingsDuring = await bystander.pings - pingsBefore
        let steps = await chain.steps
        let stopped = await chain.stopped
        let verdict: String
        if !ready {
            verdict = "inconclusive"
        } else if stopped == .stop {
            verdict = "fair"
        } else if stopped == .cap {
            verdict = pingsDuring == 0 ? "starved" : "capped-with-bystander"
        } else {
            verdict = "inconclusive"
        }
        print("P1076 via=\(via) verdict=\(verdict) stopperReady=\(ready) answered=\(answered) stopped=\(String(describing: stopped)) steps=\(steps) bystanderPings=\(pingsDuring) elapsed=\(elapsed) \(selfChainWorkerWidth())")
        #expect(answered, "\(via): the chain's start was never answered")
        #expect(stopped == .stop, "\(via): the chain ran \(steps) steps to its cap; the stop never stepped beside it")
    }
}
