// Failing-first probes P1–P5 of Notes/plans/2026-12-05-core-fairness-beyond-workers.md (#1076).
//
// Each case runs a chain on a turn core that reschedules itself through one of the paths
// #1074's worker budget doesn't cover, and a detached task that sends `.stop` 20 ms after the
// chain's first step. A fair core lets the stop step: the chain ends `.stop`. A starved one ends
// at its cap: the chain ends `.cap`, and the case fails. The cap is the hang bound: the chain
// stops itself after `cap` steps, so a starved run ends as a failure, not a hang (a starved
// thread can't run a timer that would end it).
//
// Paths (the plan's §2):
//   .afterBatch  (B1) each step arms its own `.afterBatch` follow-up: a chain of `continueBatch` jobs;
//   .selfQueue   (B2) each step `turn.queue`s its successor behind the chain's unheld key: released
//                     up to `maxReleasesPerBatch`, then a continuation; the fix covers it at B1's site;
//   .dueTimer    (C)  each step arms a timer at `turn.now`: the sleeper's wake loop with no sleep;
//   .selfMail    (D)  each step's `flush` posts mail to its own core: mailbox wakes;
//   .selfSend    (E)  each step's `flush` sends to its own core: one segment that never ends.
// Expected before #1076's fix: under one thread, all five end `.cap`; E ends `.cap` on any pool
// (the segment holds the actor, whatever the pool). After the fix: all five end `.stop`.
// The cap (150,000 steps) is each case's hang bound; the suite's one-minute limit is the second.
//
// Run: copy into Tests/SwiftStateTurnsTests/ on a throwaway probe branch, build once, then each
// path alone, on one CPU and on the default pool:
//   taskset -c 0 swift test --skip-build --filter "CoreFairnessProbe/afterBatch"
//   taskset -c 0 swift test --skip-build --filter "CoreFairnessProbe/selfQueue"
//   taskset -c 0 swift test --skip-build --filter "CoreFairnessProbe/dueTimer"
//   taskset -c 0 swift test --skip-build --filter "CoreFairnessProbe/selfMail"
//   taskset -c 0 swift test --skip-build --filter "CoreFairnessProbe/selfSend"
// (the same five without `taskset`), 3 runs each. Report every run's `P1076` line.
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

        var description: String {
            switch self {
            case .afterBatch: "afterBatch"
            case .selfQueue: "selfQueue"
            case .dueTimer: "dueTimer"
            case .selfMail: "selfMail"
            case .selfSend: "selfSend"
            }
        }
    }

    enum Input: Sendable {
        case start(cap: Int, via: Via)
        case stepped
        case stop
    }

    enum Effect: Sendable {}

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
        case .selfMail, .selfSend:
            turn.emit(.next(via), for: Self.chainKey)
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
        switch effect {}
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
                case .afterBatch, .selfQueue, .dueTimer: break
                }
            }
        }
    }

    var steps: Int { core.read { $0.steps } }
    var stopped: SelfChainMachine.StopCause? { core.read { $0.stopped } }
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

    /// A stop sent 20 ms after the chain starts must step before the chain's cap.
    private func starved(via: SelfChainMachine.Via) async {
        let chain = SelfChainActor()
        let stopper = Task.detached {
            await chain.started.wait()
            // wall-clock: the stopper is the bystander under test; it only has to run while the chain does
            do { try await safeTaskSleep(for: .milliseconds(20)) } catch { return }
            await chain.send(SelfChainMachine.Input.stop)
        }
        defer { stopper.cancel() }
        let clock = ContinuousClock()
        let begin = clock.now
        let answered = (try? await chain.sendAndWait(.start(cap: Self.cap, via: via), cancellation: .ignoresCancel)) != nil
        let elapsed = clock.now - begin
        let steps = await chain.steps
        let stopped = await chain.stopped
        print("P1076 via=\(via) answered=\(answered) stopped=\(String(describing: stopped)) steps=\(steps) elapsed=\(elapsed)")
        #expect(answered, "\(via): the chain's start was never answered")
        #expect(stopped == .stop, "\(via): the chain ran \(steps) steps to its cap; the stop never stepped beside it")
    }
}
