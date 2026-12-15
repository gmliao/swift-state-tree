import Synchronization
import SwiftStateTree
import SwiftStateTurns

// The debug freeze on the adapter's core (#1312 M4; plan
// `Notes/plans/2026-12-14-m4-debug-freeze-on-core.md`). A span is a record under `Key.freeze`:
// its request is the settle, its key timer the auto-resume, and its release ends the key. A
// released span's resume chain runs under its own key, `Key.freezeResume(generation)`, so a
// refreeze doesn't end it. Each caller makes two entries (an admission or a resume query, then a
// wait); the wait's step re-checks the state before it parks (plan §2.2).

/// A held span (plan §2.1).
@PlainData
package struct AdapterFreeze: Sendable, Equatable {
    package var generation: UInt64
    package var token: String
    package var count: Int
    /// Set by the settle's success step: what the response needs.
    package var settled: FreezeSettledFacts?
    /// A sync was deferred while frozen (an ordinary sync phase, `.freezeDeferSync`): the
    /// release runs it.
    package var deferredSyncNow: Bool
    /// Callers admitted before the span settled whose second entry is still to come.
    package var awaiting: Int
}

/// The settled copy's facts the response needs; the copy itself is on the flow behavior.
@PlainData
package struct FreezeSettledFacts: Sendable, Equatable {
    package var tickId: Int64
    package var membershipEpoch: UInt64
}

/// A released span that someone still needs (plan rev 1.1): removed once its resume chain ended
/// and none of its callers' second entries is still to come.
@PlainData
package struct FreezeEnded: Sendable, Equatable {
    package var outcome: FreezeOutcome
    /// The settle's own result released the span (its failure, or a keeper refusal answered
    /// as `.released`): its callers are answered at the chain's end, as today's failing caller
    /// awaits the release (Codex M1 on #1567). A resume's or the timer's release answers them
    /// at once.
    package var bySettle: Bool
    package var resuming: Bool
    package var awaiting: Int
    /// The deferred bit at the release, and the resume's decision once its chain started.
    package var runSyncNow: Bool
}

/// How a span ended: the errors the settle throws (plan §2.1).
@PlainData
package enum FreezeOutcome: Error, Sendable, Equatable {
    case released
    case settleTimedOut
    case landClosed
    case landFailed(LandFailure)
    case outputClosed(LandFailure?)

    /// The error the entry throws, as today's `debugFreeze()` throws it.
    package var error: any Error {
        switch self {
        case .released: DebugFreezeError.released
        case .settleTimedOut: DebugFreezeError.settleTimedOut
        case .landClosed: LandInputRejection.landClosed
        case .landFailed(let failure): failure
        case .outputClosed(let failure): failure ?? LandInputRejection.landClosed
        }
    }
}

/// The settle's result: the copy and its facts.
package struct FreezeSettled: Sendable {
    package let state: any StateNodeProtocol
    package let facts: FreezeSettledFacts
}

/// `.freezeAdmit`'s answer.
package struct FreezeAdmission: Sendable, Equatable {
    package let generation: UInt64
    package let token: String
    package let count: Int
    package let reused: Bool
    package let settled: Bool
}

/// `.freezeResume`'s answer.
package enum FreezeResumeAnswer: Sendable, Equatable {
    /// No live span has this token: a no-op.
    case notMatched(count: Int)
    /// A reference dropped; the span stays.
    case dropped(count: Int)
    /// The last reference: span `generation` was released in this step.
    case released(generation: UInt64)
}

/// The flow behavior's freeze slots: the settled copy (not plain data) and the land's end facts
/// the settle's success step reads (plan §2.1, §2.3).
package final class FreezeBehaviorSlots: Sendable {
    private let settled = Mutex<(generation: UInt64, settled: FreezeSettled)?>(nil)
    private let landEnd = Mutex<(@Sendable () -> FreezeOutcome?)?>(nil)

    package init() {}

    func writeSettled(_ value: FreezeSettled, generation: UInt64) {
        settled.withLock { $0 = (generation, value) }
    }

    func clearSettled(generation: UInt64) {
        settled.withLock { if $0?.generation == generation { $0 = nil } }
    }

    /// The settled copy of span `generation`, if it is the one held.
    package func settledCopy(generation: UInt64) -> FreezeSettled? {
        settled.withLock { $0?.generation == generation ? $0?.settled : nil }
    }

    /// Installed once by the adapter: the publish's three nonisolated reads.
    func installLandEnd(_ read: @escaping @Sendable () -> FreezeOutcome?) {
        landEnd.withLock { $0 = read }
    }

    func readLandEnd() -> FreezeOutcome? {
        landEnd.withLock { $0 }?()
    }
}

extension AdapterMachine {
    /// The wait payloads on `.freezeResumed(g)`: the last resume's caller, or a failed span's.
    private static let resumeCallerPayload = 0
    private static let failedCallerPayload = 1

    // MARK: Queries (plan §2.2, §2.6)

    mutating func answerFreeze(_ query: Query, _ turn: inout Turn<AdapterMachine>) -> Answer {
        defer { assertFreezeInvariants() }
        switch query {
        case .freezeAdmit(let token):
            if freeze == nil {
                freezeGeneration += 1
                turn.start(.freeze)
                freeze = AdapterFreeze(generation: freezeGeneration, token: token, count: 0, settled: nil, deferredSyncNow: false, awaiting: 0)
                _ = turn.request(.freezeSettle(generation: freezeGeneration, settleDeadline: freezeSettleDeadline), for: .freeze)
            }
            guard var record = freeze else { preconditionFailure("the admission made the record") }
            record.count += 1
            let settled = record.settled != nil
            if !settled { record.awaiting += 1 }
            freeze = record
            // Each admission re-arms the auto-resume, with the timeout set now (Codex M5).
            turn.timer(at: turn.now + freezeAutoResumeTimeout, for: .freeze, .freezeAutoResume)
            return .freezeAdmitted(FreezeAdmission(generation: record.generation, token: record.token, count: record.count,
                                                   reused: record.count > 1, settled: settled))
        case .freezeResume(let token):
            guard var record = freeze, record.token == token else {
                return .freezeResumed(.notMatched(count: freeze?.count ?? 0))
            }
            record.count -= 1
            freeze = record
            if record.count > 0 { return .freezeResumed(.dropped(count: record.count)) }
            releaseFreeze(.released, byResumeCaller: true, bySettle: false, &turn)
            return .freezeResumed(.released(generation: record.generation))
        case .freezeIsCurrent(let generation):
            return .applied(freeze?.generation == generation)
        case .freezeDeferSync:
            // Emits nothing: answered inside the keeper's sync turn (plan §2.6).
            guard freeze != nil else { return .applied(false) }
            freeze?.deferredSyncNow = true
            return .applied(true)
        default:
            preconditionFailure("answerFreeze: \(query) isn't a freeze query")
        }
    }

    // MARK: Inputs (plan §2.2–§2.5)

    mutating func handleFreeze(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
        defer { assertFreezeInvariants() }
        switch input {
        case .freezeAwaitSettled(let generation):
            awaitSettled(generation, &turn)
        case .freezeAwaitResumed(let generation):
            guard let caller = turn.input else { return }
            guard var ended = freezeEnded[generation] else {
                turn.reply(to: caller, .success(true))
                return
            }
            assert(ended.awaiting > 0, "a freeze caller's second entry wasn't counted")
            ended.awaiting -= 1
            freezeEnded[generation] = ended
            if ended.resuming {
                parkFreezeCaller(caller, on: .freezeResumed(generation), payload: Self.resumeCallerPayload, &turn)
            } else {
                turn.reply(to: caller, .success(true))
            }
            pruneFreezeEnded(generation)
        case .freezeSettleResult(let generation, let result):
            guard var record = freeze, record.generation == generation else { return }
            switch result {
            case .success(let settled):
                // The publish's reads, in the publish's segment (TA's `keeper.failure`,
                // `outputGate.failure`, `keeper.isDraining`).
                if let ended = turn.behavior.freezeSlots.readLandEnd() {
                    releaseFreeze(ended, byResumeCaller: false, bySettle: true, &turn)
                    return
                }
                turn.behavior.freezeSlots.writeSettled(settled, generation: generation)
                record.settled = settled.facts
                freeze = record
                for wait in flowHostRelease(where: { $0 == .freezeSettled(generation) }, &turn) {
                    turn.reply(to: wait.caller, .success(true))
                }
            case .failure(let outcome):
                releaseFreeze(outcome, byResumeCaller: false, bySettle: true, &turn)
            }
        case .freezeAutoResume:
            guard let record = freeze else { return }
            releaseFreeze(.released, byResumeCaller: false, bySettle: false, &turn)
            turn.emit(.freezeAutoResumed(count: record.count), for: .freezeResume(record.generation))
        case .freezeResumeStart(let generation, let keepsEvents):
            guard var ended = freezeEnded[generation], ended.resuming else { return }
            ended.runSyncNow = ended.runSyncNow || keepsEvents
            freezeEnded[generation] = ended
            _ = turn.request(.freezeKeeperResume(generation: generation), for: .freezeResume(generation))
        case .freezeKeeperResumed(let generation):
            guard let ended = freezeEnded[generation] else { return }
            if freeze != nil {
                // Frozen again meanwhile: that span's release runs the deferred sync.
                if ended.runSyncNow { freeze?.deferredSyncNow = true }
                endResumeChain(generation, &turn)
            } else {
                _ = turn.request(.freezeResumeSync(generation: generation, runSyncNow: ended.runSyncNow), for: .freezeResume(generation))
            }
        case .freezeResumeSynced(let generation, let continues):
            if freeze != nil || !continues {
                endResumeChain(generation, &turn)
            } else {
                _ = turn.request(.freezeJoinSync(generation: generation), for: .freezeResume(generation))
            }
        case .freezeJoinSynced(let generation):
            endResumeChain(generation, &turn)
        case .freezeAwaitResumedForTesting(let generation):
            guard let caller = turn.input else { return }
            if freeze?.generation == generation || freezeEnded[generation]?.resuming == true {
                parkFreezeCaller(caller, on: .freezeResumed(generation), payload: Self.resumeCallerPayload, &turn)
            } else {
                turn.reply(to: caller, .success(true))
            }
        case .freezeAwaitParkedForTesting(let key, let count):
            guard let caller = turn.input else { return }
            guard let probe = Self.parkProbe(for: key) else {
                turn.reply(to: caller, .success(false))
                return
            }
            if turn.waiterCount(on: key) >= count {
                turn.reply(to: caller, .success(true))
            } else {
                switch turn.wait(caller, on: probe, holding: .host(count)) {
                case .waiting: break
                case .refused, .expired: turn.reply(to: caller, .failure(CancellationError()))
                }
            }
        case .freezeAwaitLateSettlesForTesting(let count):
            guard let caller = turn.input else { return }
            if freezeLateSettles >= count {
                turn.reply(to: caller, .success(true))
            } else {
                switch turn.wait(caller, on: .freezeLateSettleProbe, holding: .host(count)) {
                case .waiting: break
                case .refused, .expired: turn.reply(to: caller, .failure(CancellationError()))
                }
            }
        case .setFreezeDurations(let autoResume, let settleDeadline):
            if let autoResume { freezeAutoResumeTimeout = autoResume }
            if let settleDeadline { freezeSettleDeadline = settleDeadline }
        default:
            preconditionFailure("handleFreeze: \(input) isn't a freeze input")
        }
    }

    /// The second entry of `debugFreeze()`: re-checks before it parks (Review's must on #1565).
    private mutating func awaitSettled(_ generation: UInt64, _ turn: inout Turn<AdapterMachine>) {
        guard let caller = turn.input else { return }
        if var record = freeze, record.generation == generation {
            assert(record.awaiting > 0, "a freeze caller's second entry wasn't counted")
            record.awaiting -= 1
            freeze = record
            if record.settled != nil {
                turn.reply(to: caller, .success(true))
            } else {
                parkFreezeCaller(caller, on: .freezeSettled(generation), payload: Self.resumeCallerPayload, &turn)
            }
            return
        }
        guard var ended = freezeEnded[generation] else {
            assertionFailure("a freeze caller's second entry found its span gone: its awaiting count didn't hold it")
            turn.reply(to: caller, .failure(FreezeOutcome.released))
            return
        }
        assert(ended.awaiting > 0, "a freeze caller's second entry wasn't counted")
        ended.awaiting -= 1
        freezeEnded[generation] = ended
        if ended.bySettle, ended.resuming {
            parkFreezeCaller(caller, on: .freezeResumed(generation), payload: Self.failedCallerPayload, &turn)
        } else {
            turn.reply(to: caller, .failure(ended.outcome))
        }
        pruneFreezeEnded(generation)
    }

    /// The release (plan §2.4): the key ends (the settle cancelled, the timer dropped), the
    /// settle's waiters are answered or re-parked until the chain ends, and the chain starts
    /// once `flush` sampled the events kept.
    private mutating func releaseFreeze(_ outcome: FreezeOutcome, byResumeCaller: Bool, bySettle: Bool, _ turn: inout Turn<AdapterMachine>) {
        guard let record = freeze else { return }
        let generation = record.generation
        turn.end(.freeze)
        freeze = nil
        turn.behavior.freezeSlots.clearSettled(generation: generation)
        freezeEnded[generation] = FreezeEnded(outcome: outcome, bySettle: bySettle, resuming: true,
                                              awaiting: record.awaiting + (byResumeCaller ? 1 : 0),
                                              runSyncNow: record.deferredSyncNow)
        // Released once each, by the release that removes them (plan §2.3, Codex S5).
        for wait in flowHostRelease(where: { $0 == .freezeSettled(generation) }, &turn) {
            if !bySettle {
                turn.reply(to: wait.caller, .failure(outcome))
            } else {
                parkFreezeCaller(wait.caller, on: .freezeResumed(generation), payload: Self.failedCallerPayload, &turn)
            }
        }
        turn.start(.freezeResume(generation))
        turn.emit(.freezeReleased(generation: generation), for: .freezeResume(generation))
    }

    /// Every branch of the chain ends here, once (plan §2.4).
    private mutating func endResumeChain(_ generation: UInt64, _ turn: inout Turn<AdapterMachine>) {
        turn.end(.freezeResume(generation))
        guard var ended = freezeEnded[generation] else { return }
        ended.resuming = false
        freezeEnded[generation] = ended
        for wait in flowHostRelease(where: { $0 == .freezeResumed(generation) }, &turn) {
            if wait.payload.host == Self.failedCallerPayload {
                turn.reply(to: wait.caller, .failure(ended.outcome))
            } else {
                turn.reply(to: wait.caller, .success(true))
            }
        }
        pruneFreezeEnded(generation)
    }

    private mutating func parkFreezeCaller(_ caller: InputID, on key: BarrierKey, payload: Int, _ turn: inout Turn<AdapterMachine>) {
        switch turn.wait(caller, on: key, holding: .host(payload)) {
        case .waiting:
            // Tests waiting for this park (`.freezeAwaitParkedForTesting`).
            guard let probe = Self.parkProbe(for: key) else { return }
            let parked = turn.waiterCount(on: key)
            for wait in flowHostRelease(where: { $0 == probe }, &turn) {
                if parked >= wait.payload.host ?? 0 {
                    turn.reply(to: wait.caller, .success(true))
                } else if case .waiting = turn.wait(wait.caller, on: probe, holding: .host(wait.payload.host ?? 0)) {
                } else {
                    turn.reply(to: wait.caller, .failure(CancellationError()))
                }
            }
        case .refused, .expired: turn.reply(to: caller, .failure(CancellationError()))
        }
    }

    /// A released span's settle result arrived late: the core drops it (refusal by absence,
    /// plan §2.8). Counted, and the rows waiting for it answered.
    mutating func noteLateFreezeSettle(_ turn: inout Turn<AdapterMachine>) {
        freezeLateSettles += 1
        for wait in flowHostRelease(where: { $0 == .freezeLateSettleProbe }, &turn) {
            let wanted = wait.payload.host ?? 0
            if freezeLateSettles >= wanted {
                turn.reply(to: wait.caller, .success(true))
            } else if case .waiting = turn.wait(wait.caller, on: .freezeLateSettleProbe, holding: .host(wanted)) {
            } else {
                turn.reply(to: wait.caller, .failure(CancellationError()))
            }
        }
    }

    private static func parkProbe(for key: BarrierKey) -> BarrierKey? {
        switch key {
        case .freezeSettled(let generation): .freezeParkProbe(generation, resumed: false)
        case .freezeResumed(let generation): .freezeParkProbe(generation, resumed: true)
        default: nil
        }
    }

    private mutating func pruneFreezeEnded(_ generation: UInt64) {
        guard let ended = freezeEnded[generation], !ended.resuming, ended.awaiting == 0 else { return }
        freezeEnded[generation] = nil
    }

    /// Debug builds: the record and its key agree.
    private func assertFreezeInvariants() {
        assert(freeze.map { $0.count > 0 } ?? true, "a held freeze span has no reference")
    }
}
