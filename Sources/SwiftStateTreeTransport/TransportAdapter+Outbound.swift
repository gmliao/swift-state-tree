// Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
//
// Every frame the adapter sends goes through its ordered OutboundWriter (#60), addressed to
// single sessions of this land (#84).

import Foundation
import SwiftStateTree
import Logging
import SwiftStateTurns

extension TransportAdapter {
    /// Enqueues `data` for `sessionID`, in issue order with every other frame of this adapter.
    ///
    /// Used by `LandRouter` for frames of a session that joined this land (the join response and
    /// later errors), so they cannot overtake or trail this land's state frames. `kind` is the
    /// frame type of the encoder that produced `data`; it defaults to `.binary`, the type every
    /// frame had before frames carried one.
    public func enqueueOutbound(_ data: Data, to sessionID: SessionID, kind: WebSocketFrameKind = .binary) {
        enqueueFrames([sessionFrame(data, kind: kind, to: sessionID)])
    }

    /// Enqueues `data` once per session, in the given order.
    func enqueueOutbound(_ data: Data, kind: WebSocketFrameKind, toSessions sessionIDs: [SessionID]) {
        guard !sessionIDs.isEmpty else { return }
        enqueueFrames(sessionIDs.map { sessionFrame(data, kind: kind, to: $0) })
    }

    /// Enqueues pre-built frames as one writer element (a sync phase's commit enqueues all its
    /// frames in one call, tagged `isSyncCycle` for the back-pressure rule unless it is a
    /// joiner's firstSync). Frames for an ended session (see `endedSessions`) are dropped here.
    ///
    /// Once the land's output gate has closed, every frame is dropped here and counted
    /// (`framesDroppedLandFailed`, #696): an answer, an error or join reply, a router frame. The
    /// check is in the same segment as the enqueue. A session's final frame and the failure's
    /// 4016 closes don't come through here (`sendFinalFrameAndClose`, `landDidFail`), so they
    /// still go out.
    func enqueueFrames(_ frames: [SessionFrame], isSyncCycle: Bool = false) {
        #if DEBUG
        noteOutboundInputForTesting(frames)
        #endif
        guard !outputGate.isClosed else {
            framesDroppedLandFailed += frames.count
            // After the commit in progress, if any: the gate can close while a sync commit's part
            // 3 runs (a failure posted from another thread), and the logger's level and its line
            // are a host's code (Review on #1246).
            let logger = outboundLogger, landID = landIDForOutbound, count = frames.count
            logAfterCommit {
                guard logger.logLevel <= .debug else { return }
                logger.debug("Frames dropped: the land's output is closed", metadata: [
                    "landID": .string(landID),
                    "frames": .stringConvertible(count),
                ])
            }
            return
        }
        // One read per batch (#1711 r1, #1698 §1.3's named point), the ended set read in place.
        let live = sessionsRead { sessions in sessions.ended.isEmpty ? frames : frames.filter { !sessions.ended.contains($0.sessionID) } }
        guard !live.isEmpty else { return }
        writeElement(live, isSyncCycle: isSyncCycle)
    }

    /// Hands one element to the writer. When the writer drops it over its ceiling, every session
    /// it addressed is ended and disconnected: those clients missed frames that later diffs
    /// assume they have, so they must rejoin and get a fresh firstSync (#61 adds a per-session
    /// policy).
    ///
    /// Its log lines, the writer's included, wait for the end of the sync commit in progress
    /// (`logAfterCommit`, #1105).
    func writeElement(_ frames: [SessionFrame], isSyncCycle: Bool = false) {
        #if DEBUG
        let enqueued = takeWriterDropForTesting()
            ? .droppedOverCeiling
            : outboundWriter.enqueue(frames, isSyncCycle: isSyncCycle, log: { logAfterCommit($0) })
        #else
        let enqueued = outboundWriter.enqueue(frames, isSyncCycle: isSyncCycle, log: { logAfterCommit($0) })
        #endif
        guard enqueued == .droppedOverCeiling else { return }
        var addressed: [SessionID] = []
        var seen = Set<SessionID>()
        for frame in frames where seen.insert(frame.sessionID).inserted {
            addressed.append(frame.sessionID)
        }
        outboundCeilingDisconnects += addressed.count
        let logger = outboundLogger, landID = landIDForOutbound, total = outboundCeilingDisconnects
        logAfterCommit {
            logger.error("Disconnecting sessions after an outbound frame drop (writer ceiling)", metadata: [
                "landID": .string(landID),
                "sessions": .string(addressed.map(\.rawValue).joined(separator: ",")),
                "serverInitiatedDisconnectsTotal": .stringConvertible(total),
            ])
        }
        let transport = self.transport
        if !transportSupportsCloseSession, !warnedNoCloseSession {
            warnedNoCloseSession = true
            let transportType = String(describing: type(of: transport))
            logAfterCommit {
                logger.warning("Transport cannot close sessions: the ended sessions stay connected but get no frames until they reconnect", metadata: [
                    "landID": .string(landID),
                    "transport": .string(transportType),
                ])
            }
        }
        writersDropped(addressed)
    }

    /// A writer drop's model part (plan #1698 §4): one `checkedQuery(.writersDropped)`, whose
    /// own branches pick the form from the core's state at the drop: in the adapter's segment
    /// (its `flush`) the answer steps there and its owes join that segment's hand-off; nested
    /// under another member's step (the keeper's sync phase) a nested entry, whose end hands
    /// the owes off before that step returns; otherwise an answered entry. Refused (a nested
    /// entry into a recorded or replayed core), a task makes the answered entry instead (row
    /// O6): the fields are marked and the closes owed there.
    func writersDropped(_ sessions: [SessionID]) {
        guard !sessions.isEmpty else { return }
        #if DEBUG
        let answer = writersDroppedRefusedForTesting ? nil : checkedQuery(.writersDropped(sessions), in: domain)
        #else
        let answer = checkedQuery(.writersDropped(sessions), in: domain)
        #endif
        guard case .closeEnds(let ends)? = answer else {
            writersDroppedDeferred += 1
            Task { self.writersDroppedLater(sessions) }
            return
        }
        finishWriterDropEnds(ends)
    }

    /// The refused-nested fallback's answered entry (row O6).
    private func writersDroppedLater(_ sessions: [SessionID]) {
        defer {
            writersDroppedLaterRuns += 1
            let waiters = writersDroppedLaterWaiters
            writersDroppedLaterWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        guard case .closeEnds(let ends)? = modelQuery("writersDropped", .writersDropped(sessions)) else { return }
        finishWriterDropEnds(ends)
    }

    /// The host parts of a writer drop's ends: the started attempts' cancels and the owed
    /// answers' end objects.
    private func finishWriterDropEnds(_ ends: [CloseEndFacts]) {
        for end in ends {
            if let key = end.cancelKey { joinAttemptHosts[key]?.handle?.cancel() }
            dropRouterAnswerHost(end.owedKey)
        }
    }

    /// Sends `data` to the session as its last frame, then closes the session with `close`: one
    /// writer element holding the frame, and the close behind it
    /// (`Transport.closeSessionAfterQueuedFrames`), so the close can't overtake the frame. Later
    /// frames for the session are dropped. On NIO the frame is handed to the channel before the
    /// close; a client that stopped reading may still not receive it.
    ///
    /// The frame and every close carry the session's connection generation, `generation` or else
    /// the one recorded for it, so none of them reaches a later connection that reuses the ID
    /// (#531). With neither, they act by ID.
    ///
    /// A session that has already ended gets no frame. Its close still goes through the writer,
    /// behind what is queued (#911): the first close decided for the connection is the one it
    /// gets, so an ordered close already pending (a supersede's 4017) keeps its frames and its
    /// code, and after an at-once close or a disconnect there is nothing left to close.
    ///
    /// A `generation` other than the one recorded for the session is an older connection's: a
    /// later connection the adapter registered under the ID took over, so nothing here is for
    /// it, and no adapter state changes (#911).
    /// `endsInbound`: the session's inbound closes and its queue ends in the same step; the
    /// frames that queue held are returned (an inbound overflow's close).
    @discardableResult
    func sendFinalFrameAndClose(_ data: Data, kind: WebSocketFrameKind, to sessionID: SessionID, generation: UInt64? = nil, close: SessionClose = .normal, attemptEnd: JoinAttemptEnd? = nil, endsInbound: Bool = false) -> Int {
        // One query, the site's first statement (Review SHOULD-4 on #546 B3-1c PR 1): the
        // older-connection checks (#911; #1097, I1), the close generation, the owed answer's take
        // (#546 B3-3d §R6.2: a failed take sends and closes nothing), the attempt's close mark and
        // the ended mark are its step. Marking ended before the enqueue below is the same: no
        // take sits between them, and this enqueue isn't filtered by the ended set.
        #if DEBUG
        noteTakeProbeForTesting("finalFrame", "start")
        #endif
        let owedBy: UInt64?? = attemptEnd.map { $0.membershipItemKey }
        // The model part is `.finalClose`'s step, which owes the writer element (plan #1698 §4,
        // #546 B3-1c PR 1 commit 5): the frame with its close, or the close behind the queued
        // frames for a session that had ended (#911); its command enqueues it, and on a refused
        // enqueue closes detached.
        #if DEBUG
        noteTakeProbeForTesting("finalFrame", "step")
        #endif
        guard case .finalFrame(let facts?)? = modelQuery("sendFinalFrameAndClose", .finalClose(sessionID, generation: generation, owedBy: owedBy, frame: data, FinalCloseSpec(kind: kind, close: close), endsInbound: endsInbound)) else { return 0 }
        #if DEBUG
        noteTakeProbeForTesting("finalFrame", "after")
        #endif
        if case let key?? = owedBy { dropRouterAnswerHost(key) }
        if let key = facts.cancelKey { joinAttemptHosts[key]?.handle?.cancel() }
        #if DEBUG
        noteTakeProbeForTesting("finalFrame", "end")
        #endif
        return facts.inboundDropped
    }

    /// A frame for `sessionID`, stamped with the connection generation recorded for it.
    func sessionFrame(_ data: Data, kind: WebSocketFrameKind, to sessionID: SessionID) -> SessionFrame {
        SessionFrame(data: data, sessionID: sessionID, connectionGeneration: knownConnectionGeneration(of: sessionID), kind: kind)
    }

    /// A frame for `sessionID` from encoded bytes that carry their frame type.
    func sessionFrame(_ frame: EncodedFrame, to sessionID: SessionID) -> SessionFrame {
        sessionFrame(frame.data, kind: frame.kind, to: sessionID)
    }

    /// The sessions of this land a transport target addresses. The writer only carries single
    /// sessions; group targets are resolved from this adapter's membership, never by the shared
    /// transport (whose `.broadcast` and player map span every land on it, #84).
    ///
    /// A joining session is left out of targeted events. A join that completes in a turn gets
    /// nothing before its JoinResponse, a frame of its flip (#69): `frame`, the event being
    /// sent, is held for it and sent after its firstSync (`holdOrDropEvent`). Otherwise the
    /// event is counted as dropped for it.
    func sessionIDs(for target: OutboundTarget, holding frame: EncodedFrame? = nil) -> [SessionID] {
        switch target {
        case .session(let sessionID):
            guard !isJoiningInTurn(sessionID) else {
                holdOrDropEvent(frame, for: sessionID)
                return []
            }
            return [sessionID]
        case .player(let playerID):
            var joined: [SessionID] = []
            for sessionID in membershipSessionIDs(for: playerID) {
                if !isJoining(sessionID) {
                    joined.append(sessionID)
                } else if isJoiningInTurn(sessionID) {
                    holdOrDropEvent(frame, for: sessionID)
                } else {
                    noteEventsDroppedForJoiningSessions(1)
                }
            }
            return joined
        case .broadcast:
            return joinedSessionIDs().filter { !isJoining($0) }
        case .broadcastExcept(let excluded):
            return joinedSessionIDs().filter { $0 != excluded && !isJoining($0) }
        }
    }

    /// Whether the writer still holds a sync cycle element (state frames) that has not been
    /// handed to the transport. The sync back-pressure rule: a new state cycle waits while this
    /// is true. Event and action-response elements are not counted, so an event-heavy land never
    /// suppresses its own state syncs.
    /// After teardown (`finish`) it is false: later frames are dropped anyway, and a sync
    /// request must not be deferred behind elements that will never drain.
    var hasPendingStateElement: Bool {
        !outboundWriter.isFinished && outboundWriter.backlog.syncCycleElements > 0
    }

    /// Queued frames of the outbound writer (tests and diagnostics).
    func outboundBacklog() -> OutboundBacklog {
        outboundWriter.backlog
    }

    /// Sessions disconnected by the server after a writer ceiling drop (tests and diagnostics).
    func outboundCeilingDisconnectCount() -> Int {
        outboundCeilingDisconnects
    }

    /// Waits until every frame enqueued so far was handed to the transport, or `timeout`
    /// passes. Returns whether the backlog drained. For tests and diagnostics: a sync cycle
    /// never waits for the writer. Only covers frames enqueued so far: a requested sync turn that
    /// has not run yet enqueues later, so wait for its frames before asserting exact counts.
    /// Not a supported API: a benchmark uses it to count bytes only after they were handed over.
    @_spi(Diagnostics) public func waitForOutboundDrain(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while outboundWriter.backlog.elements > 0 {
            guard ContinuousClock.now < deadline else { return false }
            try? await safeTaskSleep(for: .milliseconds(1))
        }
        return true
    }

    /// Tests only: returns once the outbound writer handed every queued frame to the transport,
    /// as `waitForOutboundDrain` checks, but woken by the writer's consumer instead of polled.
    /// Background sync work (the lag timer's request) is the caller's to
    /// hold or await.
    func waitForOutboundIdleForTesting() async {
        await outboundWriter.waitForIdle()
    }

    /// Tests only: waits until no background sync work is left: every flow the adapter began
    /// (the lag timer's request) has ended, including any it began in turn, the keeper's requested sync work is done, and the
    /// outbound writer has handed every frame to the transport.
    /// Every round awaits a real completion (a Task, the writer's sync-cycle drain, the outbound
    /// drain); `timeout` is only a backstop and returns `false`. Syncs the caller started itself
    /// are the caller's to await. Use it instead of `waitForOutboundDrain` before comparing a
    /// client's view with the server's: a deferred phase is run by a retry that may not have
    /// enqueued anything yet (#142).
    func waitForSyncQuiescenceForTesting(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        // A cancelled caller stops here: its barrier wait ends at once on cancel, so the loop
        // would otherwise spin on a live background sync until the deadline.
        while !Task.isCancelled {
            if hasLiveBackgroundSyncs {
                // A barrier wait on the core: cancelled and awaited at the deadline, so no waiter
                // stays parked (`completesCancelling`).
                guard await Self.completesCancelling(by: deadline, { await self.waitForBackgroundIdleForTesting() }) else { return false }
                continue
            }
            // The keeper's requested sync work (#546 L2a): a writer-drain retry, a join-sync turn,
            // a requested turn after a turn.
            if await keeperHasRequestedSyncWorkForTesting() {
                guard await Self.completes(by: deadline, { await self.waitForKeeperRequestedSyncWorkForTesting() }) else { return false }
                continue
            }
            let writer = outboundWriter
            guard await Self.completes(by: deadline, { await writer.waitForSyncCycleDrain() }) else { return false }
            guard await waitForOutboundDrain(timeout: max(.zero, deadline - ContinuousClock.now)) else { return false }
            if !hasLiveBackgroundSyncs, !(await keeperHasRequestedSyncWorkForTesting()) { return true }
        }
        return false
    }

    /// Whether `operation` finished before `deadline`, for an operation that is a `.cancelsCall`
    /// barrier wait on the adapter's core (#546 B2-1, plan 2026-12-05 §4.6). At the deadline its
    /// task is cancelled and then awaited, so when this returns `false` the wait was withdrawn
    /// and no waiter stays parked. A `.cancelsCall` wait always ends on cancel, so the await is
    /// bounded. The caller's cancellation is forwarded to the operation, and answers `false`. Any other operation keeps
    /// `completes(by:)`, which leaves a hung one running.
    static func completesCancelling(by deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        let task = Task { await operation() }
        return await withTaskCancellationHandler {
            // A cancelled caller's wait returned early: that isn't completion.
            if await completes(by: deadline, { await task.value }) { return !Task.isCancelled }
            task.cancel()
            await task.value
            return false
        } onCancel: {
            task.cancel()
        }
    }

    /// Whether `operation` finished before `deadline`. Unstructured, so a hung `operation` is
    /// left running instead of blocking the caller (as `OutboundWriter`'s finish timeout).
    private static func completes(by deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        await withCheckedContinuation { (result: CheckedContinuation<Bool, Never>) in
            let once = OutboundResumeOnce(result)
            let timer = Task {
                try? await safeTaskSleep(for: max(.zero, deadline - ContinuousClock.now))
                once.resume(false)
            }
            Task {
                await operation()
                once.resume(true)
                timer.cancel()
            }
        }
    }
}

/// An encoder's frame prefix cache counts (`TransportAdapter.framePrefixCacheCounts()`).
/// Diagnostics; not a supported API.
@_spi(Diagnostics) public struct FramePrefixCacheCounts: Sendable, Equatable, Codable {
    /// Field merge plans resumed from the cache's checkpoint.
    public var resumes = 0
    /// Patch splits taken from the cache's reference frame instead of split again.
    public var reusedSplits = 0

    public init(resumes: Int = 0, reusedSplits: Int = 0) {
        self.resumes = resumes
        self.reusedSplits = reusedSplits
    }

    /// The counts since `earlier` (a window between two reads).
    public func since(_ earlier: FramePrefixCacheCounts) -> FramePrefixCacheCounts {
        FramePrefixCacheCounts(resumes: resumes - earlier.resumes, reusedSplits: reusedSplits - earlier.reusedSplits)
    }

    public static func + (lhs: FramePrefixCacheCounts, rhs: FramePrefixCacheCounts) -> FramePrefixCacheCounts {
        FramePrefixCacheCounts(resumes: lhs.resumes + rhs.resumes, reusedSplits: lhs.reusedSplits + rhs.reusedSplits)
    }
}

/// Sync phases an adapter skipped before they planned.
@PlainData
public struct SyncSkipCounts: Sendable, Equatable {
    /// The writer still held a sync cycle element from an earlier phase (back-pressure).
    public var outboundBacklog: Int = 0

    public init(outboundBacklog: Int = 0) {
        self.outboundBacklog = outboundBacklog
    }
}

/// Recently ended sessions of one adapter: frames for them are dropped, also unstamped ones, so
/// a late frame for an ended connection (an action response, an error) never reaches a later
/// connection that reuses the `SessionID`. Bounded: late frames follow the end within moments,
/// so only the most recent `capacity` sessions are kept, and the insertion log is compacted
/// when stale entries (from `remove` and re-insert of a reused `SessionID`) pile up.
@PlainData
struct EndedSessionSet: Sendable {
    /// One insertion, in the log: its session and its sequence (#546 B3-1c PR 1: a named struct,
    /// so the set is plain model data).
    @PlainData
    struct Entry: Sendable {
        let sessionID: SessionID
        let seq: UInt64
    }
    /// Session → insertion sequence; eviction only removes the entry it inserted.
    private var members: [SessionID: UInt64] = [:]
    private var order: [Entry] = []
    private var head: Int = 0
    private var nextSeq: UInt64 = 0
    let capacity: Int

    init(capacity: Int = 4096) {
        self.capacity = max(1, capacity)
    }

    var isEmpty: Bool { members.isEmpty }

    func contains(_ sessionID: SessionID) -> Bool {
        members[sessionID] != nil
    }

    mutating func insert(_ sessionID: SessionID) {
        guard members[sessionID] == nil else { return }
        nextSeq += 1
        members[sessionID] = nextSeq
        order.append(Entry(sessionID: sessionID, seq: nextSeq))
        while members.count > capacity, head < order.count {
            let oldest = order[head]
            head += 1
            if members[oldest.sessionID] == oldest.seq {
                members.removeValue(forKey: oldest.sessionID)
            }
        }
        if head >= capacity {
            order.removeFirst(head)
            head = 0
        }
        // Without evictions (members stay under capacity) a SessionID that is removed and
        // inserted again leaves its old entry behind: drop entries no longer in `members`.
        if order.count - head > 2 * capacity {
            order = order[head...].filter { members[$0.sessionID] == $0.seq }
            head = 0
        }
    }

    /// Length of the insertion log (tests).
    var orderCount: Int { order.count - head }

    /// The session joined again (a new connection registered under the same `SessionID`).
    mutating func remove(_ sessionID: SessionID) {
        members.removeValue(forKey: sessionID)
    }
}
