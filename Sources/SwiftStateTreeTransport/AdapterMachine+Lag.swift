import SwiftStateTree
import SwiftStateTurns

// B2-1 (#546 §4.1, Notes/plans/2026-12-09-b2-adapter-chains.md): the sync-lag state (#332) is the
// adapter machine's. The actor asks with queries (`AdapterMachine.Query`) and reads with
// `TurnCore.read`, each behind its nested-entry guard (`TransportAdapter.refusesNestedCoreEntry`).
// B2-2 runs the lag timer on the core (`.lagTimer`) and the lag steps on the core's clock: a step
// that stamps reads `turn.now`, which a recorded query replays; the commit stamps with the
// instant its plan's classification read (`SyncLagCommit.at`), and the timer re-arms one
// interval after the instant its pass ended (`.lagTimerAfterPass`).

/// The lag counters (diagnostics and tests): what the commits and the closes applied.
@PlainData
package struct SyncLagCounts: Sendable, Equatable {
    package var resyncs: Int = 0
    package var resyncsAlongside: Int = 0
    package var pendingMarks: Int = 0
    package var keyScopeResets: Int = 0
    package var keyScopeResetBytes: Int = 0
    package var slowConsumerCloses: Int = 0
    package var unresponsiveCloses: Int = 0

    package init() {}
}

/// What a committed plan hands the lag state (`applySyncLag`): its frames' sessions and what it
/// planned, with the membership facts the machine can't read (decided by the actor in the
/// commit's segment).
@PlainData
package struct SyncLagCommit: Sendable {
    /// The plan's sync sequence number.
    package var seq: UInt64
    /// The core clock's instant the plan's classification decided at (one sample for both).
    package var at: TurnInstant
    /// Sessions that got a state frame from this plan.
    package var received: Set<SessionID>
    /// The plan's resyncs: true for the lagging session (counted), false for another session of
    /// the same player.
    package var resyncs: [SessionID: Bool]
    /// The resynced sessions whose player has its firstSync: they restart; the others take the
    /// frame as one more entry.
    package var resyncEligible: Set<SessionID>
    /// Received sessions with no lag state whose full view this plan committed and which may be
    /// tracked from it (joined, not ended, firstSync received; #564).
    package var trackable: Set<SessionID>
    /// Whether tracking may start (the outbound writer isn't finished).
    package var canTrack: Bool
    package var causedKeyScopeReset: Bool
    package var keyScopeResetBytes: Int
    package var markPending: [SessionID]
}

/// What a commit's lag step did: its counts for the profiler, and whether it started tracking a
/// session (the actor then starts the lag timer).
@PlainData
package struct SyncLagCommitted: Sendable {
    package var counted: SyncLagCounts = SyncLagCounts()
    package var startedTracking: Bool = false
}

/// One timer pass's decisions: the closes due, and whether a sync is wanted.
@PlainData
package struct SyncLagTick: Sendable {
    /// No session is tracked: the timer stops.
    package var isEmpty: Bool = true
    package var closes: [SyncLagClose] = []
    package var wantsSync: Bool = false
}

/// A terminal lag close the timer found due.
@PlainData
package struct SyncLagClose: Sendable, Equatable {
    package var sessionID: SessionID
    package var code: UInt16
}

extension AdapterMachine {
    /// The lag queries (`answer`).
    /// Only the steps that stamp read `turn.now` (a clock read the segment's diagnostics count).
    mutating func answerLag(_ query: Query, _ turn: inout Turn<AdapterMachine>) -> Answer {
        switch query {
        case .lagPolicy(let policy):
            lagPolicy = policy
            return .done
        case .lagStart(let sessionID, let seq, let at):
            lag[sessionID] = SyncLagSession(firstSyncSeq: seq, committedAt: at ?? turn.now)
            return .done
        case .lagAck(let sessionID, let seq):
            guard lag[sessionID] != nil else { return .applied(false) }
            lag[sessionID]?.ack(seq, at: turn.now)
            return .applied(true)
        case .lagEnd(let sessionID):
            lag.removeValue(forKey: sessionID)
            return .done
        case .lagEndAll:
            lag.removeAll()
            return .done
        case .lagClose(let sessionID, let code, let at):
            guard let phase = lag[sessionID]?.phase, phase != .closing else { return .applied(false) }
            lag[sessionID]?.apply(.close(code), at: at ?? turn.now)
            if code == SessionClose.Code.slowConsumer {
                lagCounts.slowConsumerCloses += 1
            } else {
                lagCounts.unresponsiveCloses += 1
            }
            return .applied(true)
        case .lagCommit(let commit):
            return .committed(applyLagCommit(commit, at: commit.at))
        case .lagTick(_, let ended):
            // The ended sessions are read here, after the take (#1711 r1); `ended` adds any the
            // caller names.
            var endedNow = ended
            for session in lag.keys where sessions.ended.contains(session) { endedNow.insert(session) } // unordered: into-set-or-dict
            return .tick(lagTick(at: turn.now, ended: endedNow))
        case .joinBudgetExpired, .mailedJoinBudgetExpired, .endSuperseded, .waiterCountForTesting, .lagTimerAfterPass,
             .freezeAdmit, .freezeResume, .freezeIsCurrent, .freezeDeferSync, .joinAnswered, .takeJoinAnswer,
             .inboundQueueEnd, .inboundQueueEndAll, .takeMailbox, .disconnectEnds, .leaveCompleted, .sessions, .endSession, .closeEnds, .landFailed, .teardownEnds, .landFailedEndsMembership, .closeInboundQueue, .finalClose, .writersDropped, .lagCloseEnd:
            preconditionFailure("answerLag: \(query) is answered by answer(_:_:)")
        }
    }

    /// The commit's lag step, in `applySyncLag`'s order: the frames enter their sessions' FIFOs,
    /// new tracking starts, the resyncs restart, the firstSync's tracking starts, the pending
    /// marks are applied. The closes are the actor's (`closeLaggingSession`).
    private mutating func applyLagCommit(_ commit: SyncLagCommit, at now: TurnInstant) -> SyncLagCommitted {
        var done = SyncLagCommitted()
        let seq = commit.seq
        for sessionID in commit.received where commit.resyncs[sessionID] == nil { // unordered: per-session-bookkeeping
            if lagPolicy.decisionsOff {
                lag[sessionID]?.committedKeepingNewest(seq, at: now)
            } else {
                lag[sessionID]?.committed(seq, at: now)
            }
        }
        // A joined session with no lag state whose full view this plan committed (#564).
        for sessionID in commit.received // unordered: per-session-bookkeeping
        where lag[sessionID] == nil && commit.trackable.contains(sessionID) {
            if startTracking(sessionID, commit, at: now) { done.startedTracking = true }
        }
        var resynced = false
        for (sessionID, counted) in commit.resyncs where commit.received.contains(sessionID) { // unordered: per-session-bookkeeping
            guard commit.resyncEligible.contains(sessionID) else {
                // It still got a state frame (its share of a broadcast frame): one more entry.
                lag[sessionID]?.committed(seq, at: now)
                continue
            }
            if counted {
                lag[sessionID]?.resynced(snapshotSeq: seq, at: now, policy: lagPolicy)
                done.counted.resyncs += 1
                resynced = true
            } else {
                lag[sessionID]?.resyncedAlongside(snapshotSeq: seq, at: now)
                done.counted.resyncsAlongside += 1
            }
        }
        if resynced && commit.causedKeyScopeReset {
            done.counted.keyScopeResets = 1
            done.counted.keyScopeResetBytes = commit.keyScopeResetBytes
        }
        for sessionID in commit.markPending {
            lag[sessionID]?.apply(.markPending, at: now)
            done.counted.pendingMarks += 1
        }
        lagCounts.resyncs += done.counted.resyncs
        lagCounts.resyncsAlongside += done.counted.resyncsAlongside
        lagCounts.keyScopeResets += done.counted.keyScopeResets
        lagCounts.keyScopeResetBytes += done.counted.keyScopeResetBytes
        lagCounts.pendingMarks += done.counted.pendingMarks
        return done
    }

    private mutating func startTracking(_ sessionID: SessionID, _ commit: SyncLagCommit, at now: TurnInstant) -> Bool {
        guard commit.canTrack else { return false }
        lag[sessionID] = SyncLagSession(firstSyncSeq: commit.seq, committedAt: now)
        return true
    }

    /// One timer pass's decisions, with the plan's function. It applies nothing: the actor
    /// closes what is due (`closeLaggingSession`) and requests the sync.
    private func lagTick(at now: TurnInstant, ended: Set<SessionID>) -> SyncLagTick {
        var tick = SyncLagTick()
        tick.isEmpty = lag.isEmpty
        // A session already ended (a writer-ceiling drop, a 4008) waits for its disconnect.
        // By session ID (#1580): the closes run in this order, which the lag map's per-process
        // order would otherwise set.
        for (sessionID, session) in lag.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where !ended.contains(sessionID) {
            switch session.decide(now: now, policy: lagPolicy) {
            case .none:
                continue
            case .close(let code):
                tick.closes.append(SyncLagClose(sessionID: sessionID, code: code))
            case .markPending, .resync:
                tick.wantsSync = true
            }
        }
        return tick
    }
}
